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
    /// Extra arguments passed to the installer, e.g. a silent-install flag so the
    /// one-click flow doesn't strand the user on an interactive wizard. Only set
    /// where the flag is known-good for that vendor's installer (else interactive).
    public var installerArgs: [String] = []
    /// Whether the platform installer/client requires a `.NET` runtime (satisfied on demand
    /// via WineHQ's official `wine-mono` MSI rather than bundling it in the app image).
    public var requiresDotNet: Bool = false
    /// Where the platform's client lands inside `drive_c`, relative to it, so the
    /// installed client can be added to the bottle's program list. The first
    /// candidate that exists wins.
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
                "Program Files (x86)/Epic Games/Launcher/Portal/Binaries/Win64/EpicGamesLauncher.exe",
                "Program Files (x86)/Epic Games/Launcher/Portal/Binaries/Win32/EpicGamesLauncher.exe",
                "Program Files/Epic Games/Launcher/Portal/Binaries/Win64/EpicGamesLauncher.exe",
                "Program Files/Epic Games/Launcher/Portal/Binaries/Win32/EpicGamesLauncher.exe",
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

/// Thin Swift bridge to `runtime/http` (`libflagon_http.a`). Keeps all HTTP
/// transport, Range chunking, retries, and `.part`/`.resume` persistence in C++.
private enum NativeHttpBridge {
    private struct SpeedTracker {
        var lastTime: Double = CFAbsoluteTimeGetCurrent()
        var lastBytes: Int64 = 0
        var emaBytesPerSec: Double = 0
    }

    private final class CallbackBox: @unchecked Sendable {
        let displayName: String
        let onStatus: (@Sendable (String, Double?) -> Void)?
        let cancelled = Mutex<Bool>(false)
        let speed = Mutex<SpeedTracker>(SpeedTracker())

        init(displayName: String, onStatus: (@Sendable (String, Double?) -> Void)?) {
            self.displayName = displayName
            self.onStatus = onStatus
        }

        func markCancelled() {
            cancelled.withLock { $0 = true }
        }

        func isCancelled() -> Bool {
            cancelled.withLock { $0 }
        }

        func formattedSpeed(downloaded: Int64) -> String? {
            let rate: Double = speed.withLock { state in
                let now = CFAbsoluteTimeGetCurrent()
                let dt = now - state.lastTime
                if dt >= 0.25 && downloaded >= state.lastBytes {
                    let instant = Double(downloaded - state.lastBytes) / dt
                    state.emaBytesPerSec =
                        state.emaBytesPerSec > 0
                        ? state.emaBytesPerSec * 0.65 + instant * 0.35
                        : instant
                    state.lastTime = now
                    state.lastBytes = downloaded
                }
                return state.emaBytesPerSec
            }
            guard rate >= 1024 else { return nil }
            if rate >= 1024 * 1024 {
                return String(format: "%.1f MB/s", rate / (1024 * 1024))
            }
            return String(format: "%.0f KB/s", rate / 1024)
        }
    }

    static func download(
        from url: URL,
        to dest: URL,
        displayName: String,
        onStatus: (@Sendable (String, Double?) -> Void)? = nil
    ) async throws {
        let box = CallbackBox(displayName: displayName, onStatus: onStatus)
        let urlString = url.absoluteString
        let destPath = dest.path(percentEncoded: false)

        let result: FlagonHttpResult = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let retained = Unmanaged.passRetained(box)
                    defer { retained.release() }

                    var opts = FlagonHttpDownloadOptions()
                    flagon_http_default_options(&opts)
                    opts.user_data = retained.toOpaque()
                    opts.on_progress = { downloaded, total, userData in
                        guard let userData else { return }
                        let ctx = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                        guard let onStatus = ctx.onStatus else { return }
                        let speedSuffix = ctx.formattedSpeed(downloaded: downloaded).map { " · \($0)" } ?? ""
                        if total > 0 {
                            let doneMB = Double(downloaded) / (1024 * 1024)
                            let totalMB = Double(total) / (1024 * 1024)
                            let fraction = min(1.0, max(0.0, Double(downloaded) / Double(total)))
                            onStatus(
                                String(
                                    format: "Downloading %@… %.0f / %.0f MB%@",
                                    ctx.displayName, doneMB, totalMB, speedSuffix
                                ),
                                fraction
                            )
                        } else {
                            let doneMB = Double(downloaded) / (1024 * 1024)
                            onStatus(
                                String(format: "Downloading %@… %.1f MB%@", ctx.displayName, doneMB, speedSuffix),
                                nil
                            )
                        }
                    }
                    opts.is_cancelled = { userData in
                        guard let userData else { return false }
                        let ctx = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                        return ctx.isCancelled()
                    }

                    let res = urlString.withCString { cURL in
                        destPath.withCString { cDest in
                            flagon_http_download(cURL, cDest, &opts)
                        }
                    }
                    continuation.resume(returning: res)
                }
            }
        } onCancel: {
            box.markCancelled()
        }

        switch result.status {
        case FLAGON_HTTP_OK:
            return
        case FLAGON_HTTP_ERR_CANCELLED:
            throw CancellationError()
        case FLAGON_HTTP_ERR_HTTP_STATUS:
            throw GamingPlatformError.badResponse(platform: displayName, status: Int(result.http_code))
        case FLAGON_HTTP_ERR_CORRUPT:
            throw GamingPlatformError.corruptDownload(platform: displayName)
        default:
            let message = withUnsafePointer(to: result.error_message) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
            }
            throw GamingPlatformError.transferFailed(platform: displayName, detail: message)
        }
    }
}

public enum GamingPlatformInstaller {
    /// Download `platform`'s official installer (cached per-bottle so a retry or a
    /// second platform doesn't re-fetch) and launch it inside `bottle`.
    public static func install(
        _ platform: GamingPlatform, in bottle: Bottle,
        onStatus: (@Sendable (String, Double?) -> Void)? = nil
    ) async throws {
        if platform.requiresDotNet {
            try await WineMonoInstaller.ensureInstalled(in: bottle, onStatus: onStatus)
        }
        let installer = try await download(platform, in: bottle, onStatus: onStatus)
        onStatus?(
            String(format: NSLocalizedString("menu.platformInstalling", comment: ""), platform.name),
            nil
        )
        try await Wine.runProgram(
            at: installer, args: platform.installerArgs, bottle: bottle, waitForExit: true
        )
        guard let client = addToProgramList(platform, in: bottle) else { return }
        if GogGalaxy.isGalaxyClient(client) { GogGalaxy.clearStaleLocks(in: bottle) }
        let program = Program(url: client, bottle: bottle)
        await program.launch()
    }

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

    private static func cacheDirectory(for bottle: Bottle) -> URL {
        bottle.url.appending(path: "Installers", directoryHint: .isDirectory)
    }

    private static func download(
        _ platform: GamingPlatform, in bottle: Bottle,
        onStatus: (@Sendable (String, Double?) -> Void)? = nil
    ) async throws -> URL {
        let dir = cacheDirectory(for: bottle)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appending(path: platform.installerFilename)

        if isValidInstaller(dest) {
            Logger.wineKit.info("Reusing cached \(platform.name) installer at \(dest.path)")
            return dest
        }
        try? FileManager.default.removeItem(at: dest)

        Logger.wineKit.info("Downloading \(platform.name) installer from \(platform.installerURL)")
        try await NativeHttpBridge.download(
            from: platform.installerURL, to: dest, displayName: platform.name, onStatus: onStatus
        )

        guard isValidInstaller(dest) else {
            try? FileManager.default.removeItem(at: dest)
            throw GamingPlatformError.corruptDownload(platform: platform.name)
        }
        return dest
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
    case transferFailed(platform: String, detail: String)

    public var errorDescription: String? {
        switch self {
        case .badResponse(let platform, let status):
            return "Failed to download the \(platform) installer (HTTP \(status))."
        case .corruptDownload(let platform):
            return "The downloaded \(platform) installer was not a valid program — please try again."
        case .transferFailed(let platform, let detail):
            return detail.isEmpty
                ? "Failed to download the \(platform) installer."
                : "Failed to download the \(platform) installer (\(detail))."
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

    public static func ensureInstalled(
        in bottle: Bottle,
        onStatus: (@Sendable (String, Double?) -> Void)? = nil
    ) async throws {
        if isInstalled(in: bottle) {
            Logger.wineKit.info("Wine Mono already installed in bottle \(bottle.settings.name)")
            return
        }
        let msiURL = try await cachedMSI(onStatus: onStatus)
        onStatus?("Installing Wine Mono \(version)…", nil)
        let winPath = "Z:" + msiURL.path(percentEncoded: false).replacingOccurrences(of: "/", with: "\\")
        Logger.wineKit.info("Installing Wine Mono \(version) silently into \(bottle.settings.name)")
        _ = try await Wine.runWine(["msiexec", "/i", winPath, "/qn"], bottle: bottle)
    }

    private static func cachedMSI(
        onStatus: (@Sendable (String, Double?) -> Void)? = nil
    ) async throws -> URL {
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
        try await NativeHttpBridge.download(
            from: downloadURL, to: dest, displayName: "Wine Mono \(version)", onStatus: onStatus
        )
        guard matchesSHA256(dest, expectedHex: sha256Hex) else {
            try? FileManager.default.removeItem(at: dest)
            throw GamingPlatformError.corruptDownload(platform: "Wine Mono \(version)")
        }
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
