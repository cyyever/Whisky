//
//  WhiskyWineInstaller.swift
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
import SemanticVersion

public class WhiskyWineInstaller {
    /// The Whisky application folder
    public static let applicationFolder = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask
    )[0].appending(path: Bundle.whiskyBundleIdentifier)

    /// The folder of all the libfrary files
    public static let libraryFolder = applicationFolder.appending(path: "Libraries")

    /// URL to the installed `wine` `bin` directory
    public static let binFolder: URL = libraryFolder.appending(path: "Wine").appending(path: "bin")

    public static func isWhiskyWineInstalled() -> Bool {
        migrateLegacyLibrariesIfNeeded()
        return whiskyWineVersion() != nil
    }

    public static func migrateLegacyLibrariesIfNeeded() {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: libraryFolder.path) else { return }
        let legacyLibraries = fm.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0]
            .appending(path: Bundle.legacyWhiskyBundleIdentifier)
            .appending(path: "Libraries")
        guard fm.fileExists(atPath: legacyLibraries.path) else { return }
        try? fm.createDirectory(at: applicationFolder, withIntermediateDirectories: true)
        try? fm.moveItem(at: legacyLibraries, to: libraryFolder)
    }

    public static func whiskyWineVersion() -> SemanticVersion? {
        return installedInfo()?.version
    }

    /// Digests of `patches/proton-wine/*.patch`, stamped into the Wine install by
    /// build-proton-x86.sh and into the app by `make install-app`. A version
    /// number cannot do this: the whole series can change while Wine stays
    /// 11.0.0, and the app now depends on defaults those patches carry. Computed
    /// on both sides, so neither can go stale.
    public static func patchSeriesMismatch() -> PatchSeriesSkew? {
        let expected =
            (Bundle.main.object(forInfoDictionaryKey: "FlagonWinePatchDigest") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "WhiskyWinePatchDigest") as? String)
        guard let expected, !expected.isEmpty else { return nil }
        let installed = installedInfo()?.patchSeriesDigest ?? ""
        return installed == expected ? nil : PatchSeriesSkew(installed: installed, expected: expected)
    }

    /// The skew worth showing in the UI. A missing Wine install is the setup
    /// flow's job, so it is not reported here: otherwise every pre-install
    /// launch would raise a warning about a Wine that was never built.
    public static func installedPatchSeriesSkew() -> PatchSeriesSkew? {
        guard isWhiskyWineInstalled() else { return nil }
        return patchSeriesMismatch()
    }

    private static func installedInfo() -> WhiskyWineVersion? {
        do {
            let versionPlist =
                libraryFolder
                .appending(path: "WhiskyWineVersion")
                .appendingPathExtension("plist")

            let decoder = PropertyListDecoder()
            let data = try Data(contentsOf: versionPlist)
            return try decoder.decode(WhiskyWineVersion.self, from: data)
        } catch {
            print(error)
            return nil
        }
    }
}

public struct WhiskyWineVersion: Codable {
    public var version = SemanticVersion(1, 0, 0)
    /// "" for a Wine installed before the stamp existed — itself a mismatch.
    public var patchSeriesDigest: String = ""
}

/// An installed Wine whose patch series differs from the one the app was built
/// against. Equatable so SwiftUI can hold it in state without redrawing loops.
public struct PatchSeriesSkew: Equatable, Sendable {
    public let installed: String
    public let expected: String

    public init(installed: String, expected: String) {
        self.installed = installed
        self.expected = expected
    }

    /// A Wine predating the stamp reports "", which would otherwise render as
    /// an empty gap in both the log header and the UI.
    public var installedDescription: String {
        installed.isEmpty ? "unstamped" : installed
    }
}
