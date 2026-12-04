//
//  Wine.swift
//  Whisky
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

import AppKit
import Foundation
import Synchronization
import os.log

public class Wine {
    /// The `bin` directory for a bottle's selected Wine backend — the canonical
    /// Path to the installed Wine `bin` directory. Proton is the only backend and
    /// installs over `Libraries/Wine`, so every bottle resolves to the same place.
    /// (The `bottle` argument is kept for call-site stability / future per-bottle Wine.)
    public static func binFolder(for _: Bottle?) -> URL {
        return WhiskyWineInstaller.binFolder
    }
    /// Path to the `wine64` binary for a bottle's selected backend
    public static func wineBinary(for bottle: Bottle?) -> URL {
        binFolder(for: bottle).appending(path: "wine64")
    }
    /// Path to the Game.app Wine loader bundle for macOS Game Mode.
    /// Falls back to `wineBinary(for:)` if `Game.app` is not present.
    public static func gameWineBinary(for bottle: Bottle?) -> URL {
        let gameLoader = binFolder(for: bottle)
            .deletingLastPathComponent()
            .appending(path: "Game.app")
            .appending(path: "Contents")
            .appending(path: "MacOS")
            .appending(path: "wine")
        if FileManager.default.isExecutableFile(atPath: gameLoader.path(percentEncoded: false)) {
            return gameLoader
        }
        return wineBinary(for: bottle)
    }
    /// Path to the `wineserver` binary for a bottle's selected backend
    private static func wineserverBinary(for bottle: Bottle?) -> URL {
        binFolder(for: bottle).appending(path: "wineserver")
    }

    /// Run a process on a executable file given by the `executableURL`
    private static func runProcess(
        name: String? = nil, args: [String], environment: [String: String], executableURL: URL, directory: URL? = nil,
        fileHandle: FileHandle?
    ) throws -> AsyncStream<ProcessOutput> {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = args
        process.currentDirectoryURL = directory ?? executableURL.deletingLastPathComponent()
        // `.environment` replaces, so a bare assignment leaves the bottle with no
        // HOME — the Vulkan loader's ICD search path. Guarded by
        // tests/env-contract-test.sh.
        //
        // DYLD_ is dropped rather than merged: we set DYLD_FALLBACK_LIBRARY_PATH,
        // but an inherited DYLD_LIBRARY_PATH is a *different* key, so the merge
        // never resolves the conflict and dyld searches it first. Running from
        // Xcode injects exactly that, plus DYLD_INSERT_LIBRARIES. Ours are
        // applied afterwards, so this only removes what the launcher inherited —
        // and no launch ever inherited one (8/8 logs carry only our own).
        process.environment = ProcessInfo.processInfo.environment
            .filter { !$0.key.hasPrefix("DYLD_") }
            .merging(environment, uniquingKeysWith: { $1 })
        process.qualityOfService = .userInitiated

        Logger.wineKit.info("Running: \(executableURL.path) \(args.joined(separator: " "))")
        Logger.wineKit.info("Environment: \(environment.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")

        return try process.runStream(
            name: name ?? args.joined(separator: " "), fileHandle: fileHandle
        )
    }

    /// Run a `wine` process with the given arguments and environment variables returning a stream of output
    private static func runWineProcess(
        name: String? = nil, args: [String], bottle: Bottle?, environment: [String: String] = [:],
        fileHandle: FileHandle?
    ) throws -> AsyncStream<ProcessOutput> {
        return try runProcess(
            name: name, args: args, environment: environment, executableURL: wineBinary(for: bottle),
            fileHandle: fileHandle
        )
    }

    /// Run a `wineserver` process with the given arguments and environment variables returning a stream of output
    private static func runWineserverProcess(
        name: String? = nil, args: [String], bottle: Bottle?, environment: [String: String] = [:],
        fileHandle: FileHandle?
    ) throws -> AsyncStream<ProcessOutput> {
        return try runProcess(
            name: name, args: args, environment: environment, executableURL: wineserverBinary(for: bottle),
            fileHandle: fileHandle
        )
    }

    /// Run a `wine` process with the given arguments and environment variables returning a stream of output
    public static func runWineProcess(
        name: String? = nil, args: [String], bottle: Bottle, environment: [String: String] = [:]
    ) throws -> AsyncStream<ProcessOutput> {
        let fileHandle = try makeFileHandle()
        fileHandle.writeApplicaitonInfo()
        fileHandle.writeInfo(for: bottle)

        return try runWineProcess(
            name: name, args: args, bottle: bottle,
            environment: constructWineEnvironment(for: bottle, environment: environment),
            fileHandle: fileHandle
        )
    }

    /// Run a `wineserver` process with the given arguments and environment variables returning a stream of output
    public static func runWineserverProcess(
        name: String? = nil, args: [String], bottle: Bottle, environment: [String: String] = [:]
    ) throws -> AsyncStream<ProcessOutput> {
        let fileHandle = try makeFileHandle()
        fileHandle.writeApplicaitonInfo()
        fileHandle.writeInfo(for: bottle)

        return try runWineserverProcess(
            name: name, args: args, bottle: bottle,
            environment: constructWineServerEnvironment(for: bottle, environment: environment),
            fileHandle: fileHandle
        )
    }

    private static let prewarmedBottlePaths = Mutex<Set<String>>([])

    /// Silently pre-warm `wineserver` (60s idle persistence) and `wineboot --init`
    /// for up to two active bottles when Flagon opens, hiding Wine's ~4.6s cold
    /// prefix startup behind the time the user spends picking an app.
    /// `wineboot --init` automatically skips prefix updates when `.update-timestamp`
    /// is current, and runs them in the background only after a Proton upgrade.
    public static func prewarmBottles(_ bottles: [Bottle]) {
        guard WhiskyWineInstaller.isWhiskyWineInstalled() else { return }
        let targets = bottles
            .filter { $0.isAvailable && !$0.pinnedPrograms.isEmpty }
            .prefix(2)

        for bottle in targets {
            let key = bottle.url.standardizedFileURL.path
            let inserted = prewarmedBottlePaths.withLock { $0.insert(key).inserted }
            guard inserted else { continue }

            let ws = Process()
            ws.executableURL = wineserverBinary(for: bottle)
            ws.arguments = ["-p60"]
            ws.environment = ProcessInfo.processInfo.environment
                .filter { !$0.key.hasPrefix("DYLD_") }
                .merging(constructWineServerEnvironment(for: bottle), uniquingKeysWith: { $1 })
            ws.standardOutput = FileHandle.nullDevice
            ws.standardError = FileHandle.nullDevice
            ws.qualityOfService = .utility
            do {
                try ws.run()
                ws.waitUntilExit()
            } catch {
                Logger.wineKit.warning("Prewarm wineserver failed for \(bottle.settings.name): \(error)")
                continue
            }

            let boot = Process()
            boot.executableURL = wineBinary(for: bottle)
            boot.arguments = ["wineboot", "--init"]
            boot.currentDirectoryURL = wineBinary(for: bottle).deletingLastPathComponent()
            boot.environment = ProcessInfo.processInfo.environment
                .filter { !$0.key.hasPrefix("DYLD_") }
                .merging(constructWineEnvironment(for: bottle), uniquingKeysWith: { $1 })
            boot.standardOutput = FileHandle.nullDevice
            boot.standardError = FileHandle.nullDevice
            boot.qualityOfService = .utility
            do {
                try boot.run()
                Logger.wineKit.info("Prewarming bottle '\(bottle.settings.name)' in background")
            } catch {
                Logger.wineKit.warning("Prewarm wineboot failed for \(bottle.settings.name): \(error)")
            }
        }
    }

    /// Convert a file URL inside `<bottle>/drive_c/` to a native Windows `C:\...` path
    /// so `.exe` launches can invoke Wine directly without a `start /unix` hop.
    private static func windowsPath(for url: URL, in bottle: Bottle) -> String {
        let driveC = bottle.url.appending(path: "drive_c").standardizedFileURL.path
        let target = url.standardizedFileURL.path
        let prefix = driveC.hasSuffix("/") ? driveC : driveC + "/"
        if target.hasPrefix(prefix) {
            let relative = target.dropFirst(prefix.count).replacingOccurrences(of: "/", with: "\\")
            return "C:\\" + relative
        }
        return url.path(percentEncoded: false)
    }

    /// Execute a Windows program in `bottle`.
    ///
    /// Fire-and-forget `.exe` launches invoke Wine directly (skipping the extra
    /// `start.exe` process hop); installers (`waitForExit: true`) and non-`.exe`
    /// files use `start /unix` (with `/wait` when waiting for exit).
    public static func runProgram(
        at url: URL, args: [String] = [], bottle: Bottle,
        environment: [String: String] = [:], waitForExit: Bool = false, gameMode: Bool = false
    ) async throws {
        // Windows 11 is the fixed target. Migrate older prefixes before their
        // first launch, and only record it after winecfg has completed.
        if bottle.settings.windowsVersion != .win11 {
            try await changeWinVersion(bottle: bottle, win: .win11)
            await MainActor.run {
                bottle.settings.windowsVersion = .win11
            }
        }
        try await enableRetinaMode(bottle: bottle)

        // Installer path: stream + log the output. `start /wait` keeps the `wine`
        // process alive until the installer exits, so the stream completes cleanly
        // (no surviving child holds the pipe open).
        if waitForExit {
            let allArgs = ["start", "/wait", "/unix", url.path(percentEncoded: false)] + args
            for await _ in try Self.runWineProcess(
                name: url.lastPathComponent, args: allArgs, bottle: bottle, environment: environment
            ) {}
            return
        }

        // Fire-and-forget launch (a game, Steam): write output to a log file so
        // there is no pipe backpressure and launched programs inherit the fd.
        // Direct `.exe` launches skip `start.exe` to save a full Wine process spawn.
        let directExe = url.pathExtension.lowercased() == "exe"
        let launchArgs = directExe
            ? [windowsPath(for: url, in: bottle)] + args
            : ["start", "/unix", url.path(percentEncoded: false)] + args
        let launcher = gameMode ? gameWineBinary(for: bottle) : wineBinary(for: bottle)
        let process = Process()
        process.executableURL = launcher
        process.arguments = launchArgs
        process.currentDirectoryURL = directExe
            ? url.deletingLastPathComponent()
            : launcher.deletingLastPathComponent()
        // As in `runProcess`, merge Whisky's environment with inherited values.
        let wineEnv = constructWineEnvironment(for: bottle, environment: environment)
        process.environment = ProcessInfo.processInfo.environment
            .filter { !$0.key.hasPrefix("DYLD_") }
            .merging(wineEnv, uniquingKeysWith: { $1 })
        process.qualityOfService = .userInitiated
        if let fileHandle = try? makeFileHandle() {
            fileHandle.writeApplicaitonInfo()
            fileHandle.writeInfo(for: bottle)
            fileHandle.writeInfo(for: process)
            process.standardOutput = fileHandle
            process.standardError = fileHandle
        } else {
            // Logging is a debugging aid; never let it stop a launch.
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        Logger.wineKit.info("Launching: \(launchArgs.joined(separator: " "))")
        try process.run()

        // Direct `.exe` launch: `process` is the app itself, so return immediately.
        if directExe { return }

        // Bounded wait for `wine start` to hand off and exit.
        for _ in 0..<300 {  // ~30s at 100ms
            if !process.isRunning { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        if process.isRunning {
            Logger.wineKit.warning("`wine start` did not exit within ~30s; abandoning the launcher")
            process.terminate()
        }
    }

    /// Run a `wineserver` command with the given arguments and return the output result
    private static func runWineserver(_ args: [String], bottle: Bottle) async throws -> String {
        var result: [ProcessOutput] = []

        for await output in try Self.runWineserverProcess(args: args, bottle: bottle, environment: [:]) {
            result.append(output)
        }

        return result.compactMap { output -> String? in
            switch output {
            case .started, .terminated:
                return nil
            case .message(let message), .error(let message):
                return message
            }
        }.joined()
    }

    @discardableResult
    /// Run a `wine` command with the given arguments and return the output result
    public static func runWine(
        _ args: [String], bottle: Bottle?, environment: [String: String] = [:]
    ) async throws -> String {
        var result: [String] = []
        let fileHandle = try makeFileHandle()
        fileHandle.writeApplicaitonInfo()
        var environment = environment

        if let bottle {
            fileHandle.writeInfo(for: bottle)
            environment = constructWineEnvironment(for: bottle, environment: environment)
        }

        for await output in try runWineProcess(
            args: args, bottle: bottle, environment: environment, fileHandle: fileHandle
        ) {
            switch output {
            case .started, .terminated:
                break
            case .message(let message), .error(let message):
                result.append(message)
            }
        }

        return result.joined()
    }

    public static func killBottle(bottle: Bottle) throws {
        Task.detached(priority: .userInitiated) {
            try await runWineserver(["-k"], bottle: bottle)
        }
    }

    /// Construct an environment merging the bottle values with the given values
    private static func constructWineEnvironment(
        for bottle: Bottle, environment: [String: String] = [:]
    ) -> [String: String] {
        let wineLibPath = WhiskyWineInstaller.libraryFolder
            .appending(path: "Wine").appending(path: "lib").path
        // Only what the launcher alone can know. The constants that used to sit
        // here — WINEMSYNC, WINE_DISABLE_IPV6, WHISKY_HIDE_VIRTUAL_AUDIO,
        // WINE_NX_COMPAT, PROTON_DISABLE_LSTEAMCLIENT, SDL_JOYSTICK_MFI — are
        // now defaults in the code that reads them (patches 0002, 0007, 0011,
        // 0016, 0017), each still overridable by setting the variable to
        // "0". A constant set here has to be mirrored by hand in every harness
        // that stands in for a GUI launch, and those mirrors drift.
        var result: [String: String] = [
            "WINEPREFIX": bottle.url.path,
            "WINEDEBUG": "-all",
            "DYLD_FALLBACK_LIBRARY_PATH": wineLibPath,
            // Rosetta reads this before Wine starts. All supported macOS
            // versions translate AVX/AVX2; advertise it so games can detect
            // those instructions without a per-bottle preference.
            "ROSETTA_ADVERTISE_AVX": "1",
        ]
        bottle.settings.environmentVariables(wineEnv: &result)
        result.merge(environment, uniquingKeysWith: { $1 })
        return result
    }

    /// Minimal environment for native arm64 `wineserver` (no Rosetta, x86_64 dylibs, or proxy injection).
    private static func constructWineServerEnvironment(
        for bottle: Bottle, environment: [String: String] = [:]
    ) -> [String: String] {
        var result: [String: String] = [
            "WINEPREFIX": bottle.url.path,
            "WINEDEBUG": "-all",
        ]
        result.merge(environment, uniquingKeysWith: { $1 })
        return result
    }
}

extension Wine {
    public static let logsFolder = FileManager.default.urls(
        for: .libraryDirectory, in: .userDomainMask
    )[0].appending(path: "Logs").appending(path: Bundle.whiskyBundleIdentifier)

    public static func makeFileHandle() throws -> FileHandle {
        if !FileManager.default.fileExists(atPath: Self.logsFolder.path) {
            try FileManager.default.createDirectory(at: Self.logsFolder, withIntermediateDirectories: true)
        }

        let dateString = Date.now.ISO8601Format()
        let fileURL = Self.logsFolder.appending(path: dateString).appendingPathExtension("log")
        try "".write(to: fileURL, atomically: true, encoding: .utf8)
        return try FileHandle(forWritingTo: fileURL)
    }
}

extension Wine {
    static func retinaConfigurationState(
        in userRegURL: URL, dpi: Int
    ) -> (retinaModeConfigured: Bool, logPixelsConfigured: Bool) {
        guard let contents = try? String(contentsOf: userRegURL, encoding: .utf8) else {
            return (false, false)
        }
        let expectedLogPixels = String(format: "dword:%08x", dpi)
        var currentSection: Substring?
        var retinaModeConfigured = false
        var logPixelsConfigured = false

        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.drop(while: { $0 == " " || $0 == "\t" })
            if line.first == "[", let closingBracket = line.firstIndex(of: "]") {
                currentSection = line[line.index(after: line.startIndex)..<closingBracket]
                continue
            }
            guard let section = currentSection else { continue }
            if section.caseInsensitiveCompare(#"Software\\Wine\\Mac Driver"#) == .orderedSame {
                if line.caseInsensitiveCompare(#""RetinaMode"="y""#) == .orderedSame {
                    retinaModeConfigured = true
                } else if line.lowercased().hasPrefix(#""retinamode"="#) {
                    retinaModeConfigured = false
                }
            } else if section.caseInsensitiveCompare(#"Control Panel\\Desktop"#) == .orderedSame {
                let target = #""LogPixels"=\#(expectedLogPixels)"#
                if line.caseInsensitiveCompare(target) == .orderedSame {
                    logPixelsConfigured = true
                } else if line.lowercased().hasPrefix(#""logpixels"="#) {
                    logPixelsConfigured = false
                }
            }
        }
        return (retinaModeConfigured, logPixelsConfigured)
    }

    /// Keep Retina pixels and the primary display's logical UI size in sync.
    public static func enableRetinaMode(bottle: Bottle) async throws {
        let dpi = await MainActor.run {
            Int((96 * (NSScreen.screens.first?.backingScaleFactor ?? 1)).rounded())
        }
        let state = Self.retinaConfigurationState(
            in: bottle.url.appending(path: "user.reg"), dpi: dpi
        )
        var commands: [[String]] = []
        if !state.retinaModeConfigured {
            commands.append([
                "reg", "add", #"HKCU\Software\Wine\Mac Driver"#, "/v", "RetinaMode",
                "/t", "REG_SZ", "/d", "y", "/f",
            ])
        }
        if !state.logPixelsConfigured {
            commands.append([
                "reg", "add", #"HKCU\Control Panel\Desktop"#, "/v", "LogPixels",
                "/t", "REG_DWORD", "/d", String(dpi), "/f",
            ])
        }
        if commands.isEmpty { return }
        for command in commands {
            for await output in try Self.runWineProcess(args: command, bottle: bottle) {
                if case .terminated(let process) = output, process.terminationStatus != 0 {
                    let message =
                        "Configuring Retina scaling failed with exit code \(process.terminationStatus)."
                    throw NSError(
                        domain: "WhiskyKit.Wine", code: Int(process.terminationStatus),
                        userInfo: [NSLocalizedDescriptionKey: message]
                    )
                }
            }
        }
    }

    @discardableResult
    public static func changeWinVersion(
        bottle: Bottle, win: WinVersion, environment: [String: String] = [:]
    ) async throws -> String {
        var result = ""
        for await output in try runWineProcess(
            args: ["winecfg", "-v", win.rawValue], bottle: bottle, environment: environment
        ) {
            switch output {
            case .started:
                break
            case .message(let message), .error(let message):
                result += message
            case .terminated(let process):
                guard process.terminationStatus == 0 else {
                    throw NSError(
                        domain: "WhiskyKit.Wine", code: Int(process.terminationStatus),
                        userInfo: [
                            NSLocalizedDescriptionKey: "winecfg failed with exit code \(process.terminationStatus)."
                        ]
                    )
                }
            }
        }
        return result
    }
}
