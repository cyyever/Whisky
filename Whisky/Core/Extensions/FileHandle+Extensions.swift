//
//  FileHandle+Extensions.swift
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

import Foundation
import os.log

extension FileHandle {
    func extract<T>(_: T.Type, offset: UInt64 = 0) -> T? {
        do {
            try self.seek(toOffset: offset)
            // A short read near EOF returns a non-nil, under-length Data; loading
            // T from it would over-read and trap. Require the full size.
            guard let data = try self.read(upToCount: MemoryLayout<T>.size),
                data.count == MemoryLayout<T>.size
            else {
                return nil
            }
            return data.withUnsafeBytes { $0.loadUnaligned(as: T.self) }
        } catch {
            return nil
        }
    }

    func write(line: String) {
        do {
            guard let data = line.data(using: .utf8) else { return }
            try write(contentsOf: data)
        } catch {
            Logger.wineKit.info("Failed to write line: \(error)")
        }
    }

    func writeApplicaitonInfo() {
        var header = String()
        let macOSVersion = ProcessInfo.processInfo.operatingSystemVersion

        header += "Flagon Version: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "")\n"
        // Which BUILD, not just which version. The marketing version is identical
        // across rebuilds, so a stale app is invisible in a log: it runs, it opens
        // bottles, it just carries different code. Stamped by `make install-app`;
        // absent for a bundle installed some other way, which is itself the answer
        // to "where did this app come from?".
        let buildSHA =
            (Bundle.main.infoDictionary?["FlagonBuildSHA"] as? String)
            ?? (Bundle.main.infoDictionary?["WhiskyBuildSHA"] as? String)
        let buildDate =
            (Bundle.main.infoDictionary?["FlagonBuildDate"] as? String)
            ?? (Bundle.main.infoDictionary?["WhiskyBuildDate"] as? String)
        if let sha = buildSHA {
            header += "Flagon Build: \(sha) built \(buildDate ?? "?")\n"
        } else {
            header += "Flagon Build: unstamped (not installed by `make install-app`)\n"
        }
        header += "Date: \(ISO8601DateFormatter().string(from: Date.now))\n"
        header +=
            "macOS Version: \(macOSVersion.majorVersion).\(macOSVersion.minorVersion).\(macOSVersion.patchVersion)\n\n"
        write(line: header)
    }

    func writeInfo(for process: Process) {
        var header = String()

        if let arguments = process.arguments {
            header += "Arguments: \(arguments.joined(separator: " "))\n\n"
        }

        if let environment = process.environment, !environment.isEmpty {
            header += "Environment:\n\(environment as AnyObject)\n\n"
        }

        write(line: header)
    }

    func writeInfo(for bottle: Bottle) {
        var header = String()
        header += "Bottle Name: \(bottle.settings.name)\n"
        header += "Bottle URL: \(bottle.url.path)\n\n"

        if let version = WhiskyWineInstaller.whiskyWineVersion() {
            header += "WhiskyWine Version: \(version.major).\(version.minor).\(version.patch)\n"
        }
        if let skew = WhiskyWineInstaller.patchSeriesMismatch() {
            let installed = skew.installedDescription
            header += "*** PATCH SERIES MISMATCH: Wine \(installed), app expects \(skew.expected)\n"
            header += "*** Run 'make proton'. Defaults that moved into Wine may be absent.\n"
            Logger.wineKit.warning(
                "Wine patch series \(installed) != app's \(skew.expected); run 'make proton'"
            )
        }
        header += "Windows Version: \(bottle.settings.windowsVersion)\n\n"

        write(line: header)
    }
}
