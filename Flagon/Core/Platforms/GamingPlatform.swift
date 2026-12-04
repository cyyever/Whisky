//
//  GamingPlatform.swift
//  WhiskyKit
//
//  This file is part of Whisky.
//
//  Whisky is free software: you can redistribute it and/or modify it under the terms
//  of the GNU General Public License as published by the Free Software Foundation,
//  either version 3 of the License, or (at your option) any later version.
//
//  Whisky is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
//  without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
//  See the GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License along with Whisky.
//  If not, see https://www.gnu.org/licenses/.
//

import CryptoKit
import Foundation
import Synchronization
import os.log

/// A PC gaming storefront whose official installer Whisky can fetch and run into
/// a bottle, so the user does not have to hunt down the right `Setup.exe`.
///
/// Only **Steam** is a validated path on this stack (the whole fork is built
/// around it — Steam CEF flags via Proton, DXVK auto-drop, Proton lock). The others
/// are provided as a convenience and run through the exact same "download the
/// vendor installer, launch it in the bottle" path; their post-install runtime
/// is not specifically tuned here.
///
/// The `installerURL`s are the vendors' stable public installer endpoints. They
/// are the single most likely thing to rot over time — when one 404s, update it
/// here rather than anywhere else.
public struct GamingPlatform: Identifiable, Hashable, Sendable {
    public let id: String
    /// Display name (a proper noun — intentionally not localized).
    public let name: String
    /// SF Symbol shown in the menu.
    public let symbol: String
    /// The vendor's official installer download URL.
    public let installerURL: URL
    /// Filename to save the download as. The extension matters: Wine's `start`
    /// dispatches `.msi` to msiexec and `.exe` directly, so it must be correct.
    public let installerFilename: String
    // `var` (not `let`): a `let` with a default value isn't overridable via the
    // memberwise initializer, so Steam couldn't set installerArgs. Instances are
    // still effectively immutable — all are `static let` constants.
    //
    /// Extra arguments passed to the installer, e.g. a silent-install flag so the
    /// one-click flow doesn't strand the user on an interactive wizard. Only set
    /// where the flag is known-good for that vendor's installer (else interactive).
    public var installerArgs: [String] = []
    /// Whether the platform installer/client requires a `.NET` runtime (satisfied on demand
    /// via WineHQ's official `wine-mono` MSI rather than bundling it in the app image).
    public var requiresDotNet: Bool = false
    /// Where the platform's client lands inside `drive_c`, relative to it, so the
    /// installed client can be added to the bottle's program list. A best-effort
    /// default path — if the vendor installed elsewhere the entry is simply not
    /// shown (the list drops entries whose file is missing).
    ///
    /// A list rather than one path: whether an installer lands in `Program Files`
    /// or `Program Files (x86)` depends on the bitness it picks at install time,
    /// which is not always what the vendor's docs imply (GOG Galaxy installs
    /// 64-bit). The first candidate that exists wins, so listing both costs
    /// nothing and avoids the client silently never appearing.
    public var installedExecutablePaths: [String] = []

    // swiftlint:disable line_length
    public static let steam = Self(
        id: "steam", name: "Steam", symbol: "cloud",
        installerURL: URL(string: "https://cdn.cloudflare.steamstatic.com/client/installer/SteamSetup.exe")!,
        installerFilename: "SteamSetup.exe",
        installerArgs: ["/S"],  // NSIS silent install — Steam bootstrapper, no wizard
        installedExecutablePaths: ["Program Files (x86)/Steam/Steam.exe"]
    )

    public static let all: [Self] = [
        steam,
        Self(
            id: "epic", name: "Epic Games", symbol: "e.circle",
            installerURL: URL(
                string:
                    "https://launcher-public-service-prod06.ol.epicgames.com/launcher/api/installer/download/EpicGamesLauncherInstaller.msi"
            )!,
            installerFilename: "EpicGamesLauncherInstaller.msi",
            installedExecutablePaths: [
                "Program Files (x86)/Epic Games/Launcher/Portal/Binaries/Win32/EpicGamesLauncher.exe"
            ]
        ),
        Self(
            id: "gog", name: "GOG Galaxy", symbol: "g.circle",
            installerURL: URL(string: "https://webinstallers.gog-statics.com/download/GOG_Galaxy_2.0.exe")!,
            installerFilename: "GOG_Galaxy_2.0.exe",
            requiresDotNet: true,
            installedExecutablePaths: [
                "Program Files/GOG Galaxy/GalaxyClient.exe",
                "Program Files (x86)/GOG Galaxy/GalaxyClient.exe",
            ]
        ),
        Self(
            id: "ea", name: "EA app", symbol: "a.circle",
            installerURL: URL(
                string: "https://origin-a.akamaihd.net/EA-Desktop-Client-Download/installer-releases/EAappInstaller.exe"
            )!,
            installerFilename: "EAappInstaller.exe",
            installedExecutablePaths: [
                "Program Files/Electronic Arts/EA Desktop/EA Desktop/EADesktop.exe",
                "Program Files (x86)/Electronic Arts/EA Desktop/EA Desktop/EADesktop.exe",
            ]
        ),
        Self(
            id: "ubisoft", name: "Ubisoft Connect", symbol: "u.circle",
            installerURL: URL(
                string: "https://ubistatic3-a.akamaihd.net/orbit/launcher_installer/UbisoftConnectInstaller.exe")!,
            installerFilename: "UbisoftConnectInstaller.exe",
            installedExecutablePaths: [
                "Program Files (x86)/Ubisoft/Ubisoft Game Launcher/UbisoftConnect.exe",
                "Program Files/Ubisoft/Ubisoft Game Launcher/UbisoftConnect.exe",
            ]
        ),
        Self(
            id: "battlenet", name: "Battle.net", symbol: "b.circle",
            installerURL: URL(
                string:
                    "https://downloader.battle.net/download/getInstallerForGame?os=win&gameProgram=BATTLENET_APP&version=Live"
            )!,
            installerFilename: "Battle.net-Setup.exe",
            installedExecutablePaths: [
                "Program Files (x86)/Battle.net/Battle.net Launcher.exe",
                "Program Files/Battle.net/Battle.net Launcher.exe",
            ]
        ),
    ]
    // swiftlint:enable line_length
}

public enum GamingPlatformInstaller {
    /// Download `platform`'s official installer (cached per-bottle so a retry or a
    /// second platform doesn't re-fetch) and launch it inside `bottle`.
    ///
    /// Runs the installer with the platform's `installerArgs`: a silent-install
    /// flag where one is known-good for that vendor (Steam passes `/S`), otherwise
    /// no args so the installer's own wizard drives it. `waitForExit` so we only
    /// report completion once the installer has actually finished.
    ///
    /// The installed client is then added to the bottle's program list and
    /// launched: these installers only lay down a bootstrapper, and the real
    /// client is fetched by its own first-run self-update, so stopping at
    /// "installed" leaves the user with a stub that looks finished but isn't.
    public static func install(
        _ platform: GamingPlatform, in bottle: Bottle,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws {
        if platform.requiresDotNet {
            try await WineMonoInstaller.ensureInstalled(in: bottle)
        }
        let installer = try await download(platform, in: bottle, onStatus: onStatus)
        onStatus?(
            String(format: NSLocalizedString("menu.platformInstalling", comment: ""), platform.name)
        )
        // waitForExit so we only report done once the installer has actually
        // finished — `start` alone is non-blocking.
        try await Wine.runProgram(
            at: installer, args: platform.installerArgs, bottle: bottle, waitForExit: true
        )
        guard let client = addToProgramList(platform, in: bottle) else { return }
        // A freshly installed client has no stale state, but the installer itself
        // may have started and stopped one (Galaxy's installer launches it), so
        // clear locks here too rather than relying on the first launch to fail.
        if GogGalaxy.isGalaxyClient(client) { GogGalaxy.clearStaleLocks(in: bottle) }
        // Deliberately not waitForExit: first run self-updates (hundreds of MB)
        // and then stays up as the client, so waiting would pin the UI's
        // progress indicator for the whole session.
        let program = Program(url: client, bottle: bottle)
        await program.launch()
    }

    /// Add the freshly installed client to the bottle's program list so it shows
    /// up on the bottle's home, and return its URL. Nil when the platform declares
    /// no path or the client isn't where we expected.
    @discardableResult
    private static func addToProgramList(_ platform: GamingPlatform, in bottle: Bottle) -> URL? {
        let driveC = bottle.url.appending(path: "drive_c")
        guard
            let url = platform.installedExecutablePaths
                .map({ driveC.appending(path: $0) })
                .first(where: { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) })
        else {
            Logger.wineKit.info(
                "\(platform.name) installed but no client at any of \(platform.installedExecutablePaths) — not listed"
            )
            return nil
        }
        if !bottle.settings.pins.contains(where: { $0.url == url }) {
            bottle.settings.pins.append(PinnedProgram(name: platform.name, url: url))
        }
        return url
    }

    /// Directory holding downloaded installers for a bottle. Kept next to the
    /// bottle metadata (outside `drive_c`) so it is scoped to the bottle and
    /// removed with it, and never scanned as an installed Windows program.
    private static func cacheDirectory(for bottle: Bottle) -> URL {
        bottle.url.appending(path: "Installers", directoryHint: .isDirectory)
    }

    private static let downloadSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        config.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: config)
    }()

    private static let rangeThresholdBytes: Int64 = 8 * 1024 * 1024
    private static let rangeChunkBytes: Int64 = 4 * 1024 * 1024
    private static let rangeWorkers: Int = 8
    private static let rangeMaxRetries: Int = 3

    private static func download(
        _ platform: GamingPlatform, in bottle: Bottle,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> URL {
        let dir = cacheDirectory(for: bottle)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appending(path: platform.installerFilename)

        // Reuse a prior download only if it still looks like a real installer.
        // A truncated transfer or an HTTP-200 HTML error/redirect body would
        // otherwise be cached forever and reused on every retry — validate the
        // magic bytes so a corrupt cache is re-fetched instead.
        if isValidInstaller(dest) {
            Logger.wineKit.info("Reusing cached \(platform.name) installer at \(dest.path)")
            return dest
        }
        try? FileManager.default.removeItem(at: dest)

        Logger.wineKit.info("Downloading \(platform.name) installer from \(platform.installerURL)")

        // Probe with HEAD to resolve redirects and check Accept-Ranges + Content-Length.
        if let probe = await probeRangeSupport(for: platform.installerURL),
            probe.acceptsRanges, probe.totalBytes >= rangeThresholdBytes
        {
            Logger.wineKit.info(
                "Using \(rangeWorkers)-connection HTTP Range download for \(platform.name) (\(probe.totalBytes) bytes)"
            )
            try await downloadRanged(
                from: probe.finalURL, totalBytes: probe.totalBytes, to: dest,
                platformName: platform.name, onStatus: onStatus
            )
        } else {
            onStatus?("Downloading \(platform.name)…")
            let (tempURL, response) = try await downloadSession.download(from: platform.installerURL)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                try? FileManager.default.removeItem(at: tempURL)
                throw GamingPlatformError.badResponse(platform: platform.name, status: http.statusCode)
            }
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: tempURL, to: dest)
        }

        // A 200 can still carry an HTML error page — reject anything that isn't a
        // PE (.exe: "MZ") or MSI compound file (0xD0CF11E0).
        guard isValidInstaller(dest) else {
            try? FileManager.default.removeItem(at: dest)
            throw GamingPlatformError.corruptDownload(platform: platform.name)
        }
        return dest
    }

    private struct RangeProbe: Sendable {
        let finalURL: URL
        let totalBytes: Int64
        let acceptsRanges: Bool
    }

    private static func probeRangeSupport(for url: URL) async -> RangeProbe? {
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        guard let (_, response) = try? await downloadSession.data(for: req),
            let http = response as? HTTPURLResponse,
            (200...299).contains(http.statusCode),
            let finalURL = http.url
        else { return nil }
        let total = http.expectedContentLength
        let acceptRanges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased()
        return RangeProbe(
            finalURL: finalURL,
            totalBytes: total,
            acceptsRanges: total > 0 && acceptRanges.contains("bytes")
        )
    }

    private final class RangeDownloadState: Sendable {
        let chunks: [(Int64, Int64)]
        let nextIndex = Mutex<Int>(0)
        let downloaded = Mutex<Int64>(0)
        let lastReport = Mutex<Date>(.distantPast)

        init(chunks: [(Int64, Int64)]) {
            self.chunks = chunks
        }

        func takeNext() -> (Int64, Int64)? {
            nextIndex.withLock { i in
                guard i < chunks.count else { return nil }
                let item = chunks[i]
                i += 1
                return item
            }
        }

        func recordBytes(_ count: Int, totalBytes: Int64) -> Int64? {
            let done = downloaded.withLock { acc -> Int64 in
                acc += Int64(count)
                return acc
            }
            let shouldReport = lastReport.withLock { prev -> Bool in
                let now = Date()
                if now.timeIntervalSince(prev) >= 0.25 || done >= totalBytes {
                    prev = now
                    return true
                }
                return false
            }
            return shouldReport ? done : nil
        }
    }

    private static func downloadRanged(
        from url: URL, totalBytes: Int64, to dest: URL,
        platformName: String, onStatus: (@Sendable (String) -> Void)?
    ) async throws {
        let partURL = dest.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: partURL)

        let fd = open(partURL.path, O_CREAT | O_RDWR | O_TRUNC, 0o644)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(fd) }
        guard ftruncate(fd, off_t(totalBytes)) == 0 else {
            let err = Int(errno)
            try? FileManager.default.removeItem(at: partURL)
            throw NSError(domain: NSPOSIXErrorDomain, code: err)
        }

        var chunks: [(Int64, Int64)] = []
        var offset: Int64 = 0
        while offset < totalBytes {
            let end = min(offset + rangeChunkBytes - 1, totalBytes - 1)
            chunks.append((offset, end))
            offset = end + 1
        }

        let state = RangeDownloadState(chunks: chunks)
        let totalMB = Double(totalBytes) / (1024 * 1024)
        onStatus?(String(format: "Downloading %@… 0 / %.0f MB (0%%)", platformName, totalMB))

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                let workerCount = min(rangeWorkers, chunks.count)
                for _ in 0..<workerCount {
                    group.addTask {
                        while let (start, end) = state.takeNext() {
                            try Task.checkCancellation()
                            let expectedLen = Int(end - start + 1)

                            let data = try await fetchRangeWithRetry(
                                url: url, start: start, end: end,
                                expectedLen: expectedLen, platformName: platformName
                            )
                            try writeAll(fd: fd, data: data, at: off_t(start))

                            if let done = state.recordBytes(data.count, totalBytes: totalBytes) {
                                let doneMB = Double(done) / (1024 * 1024)
                                let pct = min(100, Int((Double(done) * 100.0 / Double(totalBytes)).rounded()))
                                onStatus?(
                                    String(
                                        format: "Downloading %@… %.0f / %.0f MB (%d%%)",
                                        platformName, doneMB, totalMB, pct
                                    )
                                )
                            }
                        }
                    }
                }
                try await group.waitForAll()
            }
        } catch {
            try? FileManager.default.removeItem(at: partURL)
            throw error
        }

        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: partURL, to: dest)
    }

    private static func fetchRangeWithRetry(
        url: URL, start: Int64, end: Int64, expectedLen: Int, platformName: String
    ) async throws -> Data {
        var lastError: Error?
        for attempt in 0..<rangeMaxRetries {
            do {
                var req = URLRequest(url: url)
                req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                let (data, response) = try await downloadSession.data(for: req)
                if let http = response as? HTTPURLResponse,
                    http.statusCode != 206 && http.statusCode != 200
                {
                    throw GamingPlatformError.badResponse(platform: platformName, status: http.statusCode)
                }
                if data.count != expectedLen {
                    throw GamingPlatformError.corruptDownload(platform: platformName)
                }
                return data
            } catch {
                lastError = error
                if attempt + 1 < rangeMaxRetries {
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
        throw lastError ?? GamingPlatformError.corruptDownload(platform: platformName)
    }

    private static func writeAll(fd: Int32, data: Data, at offset: off_t) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = pwrite(fd, base.advanced(by: written), data.count - written, offset + off_t(written))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                written += n
            }
        }
    }

    /// True if `url` exists and begins with an installer magic number: "MZ" for a
    /// PE `.exe`, or the OLE compound-file signature for an `.msi`.
    private static func isValidInstaller(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 8), !head.isEmpty else { return false }
        let peMagic: [UInt8] = [0x4D, 0x5A]  // "MZ" (PE/exe)
        let oleMagic: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]  // MSI compound file
        let bytes = [UInt8](head)
        return bytes.starts(with: peMagic) || bytes.starts(with: oleMagic)
    }
}

public enum GamingPlatformError: LocalizedError {
    case badResponse(platform: String, status: Int)
    case corruptDownload(platform: String)

    public var errorDescription: String? {
        switch self {
        case .badResponse(let platform, let status):
            return "Failed to download the \(platform) installer (HTTP \(status))."
        case .corruptDownload(let platform):
            return "The downloaded \(platform) installer was not a valid program — please try again."
        }
    }
}

/// On-demand Wine Mono (`.NET`) runtime installer matching the version expected by
/// `vendor/proton-wine/dlls/appwiz.cpl/addons.c`. Downloaded once from WineHQ,
/// SHA-256 verified, cached under `Libraries/Cache/`, and silently installed into
/// bottles that need `.NET` (such as GOG Galaxy).
public enum WineMonoInstaller {
    private static let version = "10.4.1"
    private static let sha256Hex = "071f4b2887e1c97a11d791ff3d65be9429eed6dec4c2708888bfd546ba358e23"
    private static let filename = "wine-mono-\(version)-x86.msi"
    private static let downloadURL = URL(
        string: "https://dl.winehq.org/wine/wine-mono/\(version)/\(filename)"
    )!

    public static func isInstalled(in bottle: Bottle) -> Bool {
        let monoDir = bottle.url
            .appending(path: "drive_c")
            .appending(path: "windows")
            .appending(path: "mono")
            .appending(path: "mono-2.0")
        return FileManager.default.fileExists(atPath: monoDir.path(percentEncoded: false))
    }

    public static func ensureInstalled(in bottle: Bottle) async throws {
        if isInstalled(in: bottle) {
            Logger.wineKit.info("Wine Mono already installed in bottle \(bottle.settings.name)")
            return
        }
        let msiURL = try await cachedMSI()
        let winPath = "Z:" + msiURL.path(percentEncoded: false).replacingOccurrences(of: "/", with: "\\")
        Logger.wineKit.info("Installing Wine Mono \(version) silently into \(bottle.settings.name)")
        _ = try await Wine.runWine(["msiexec", "/i", winPath, "/qn"], bottle: bottle)
    }

    private static func cachedMSI() async throws -> URL {
        let cacheDir = WhiskyWineInstaller.libraryFolder.appending(path: "Cache", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let dest = cacheDir.appending(path: filename)

        if FileManager.default.fileExists(atPath: dest.path(percentEncoded: false)),
            matchesSHA256(dest, expectedHex: sha256Hex)
        {
            Logger.wineKit.info("Reusing cached Wine Mono MSI at \(dest.path)")
            return dest
        }
        try? FileManager.default.removeItem(at: dest)

        Logger.wineKit.info("Downloading Wine Mono \(version) from \(downloadURL)")
        let (tempURL, response) = try await URLSession.shared.download(from: downloadURL)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: tempURL)
            throw GamingPlatformError.badResponse(platform: "Wine Mono \(version)", status: http.statusCode)
        }
        guard matchesSHA256(tempURL, expectedHex: sha256Hex) else {
            try? FileManager.default.removeItem(at: tempURL)
            throw GamingPlatformError.corruptDownload(platform: "Wine Mono \(version)")
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tempURL, to: dest)
        return dest
    }

    private static func matchesSHA256(_ url: URL, expectedHex: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return digest.caseInsensitiveCompare(expectedHex) == .orderedSame
    }
}
