//
//  Bottle.swift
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

import Combine
import Foundation
import os.log

// swiftlint:disable:next todo
// TODO: Should not be unchecked!
public final class Bottle: ObservableObject, Equatable, Hashable, Identifiable, Comparable, @unchecked Sendable {
    public let url: URL
    private let metadataURL: URL
    @Published public var settings: BottleSettings {
        didSet { saveSettings() }
    }
    @Published public var inFlight: Bool = false
    @Published public var isAvailable: Bool = false
    @Published public var launchingPrograms: Set<URL> = []
    @Published public var runningPrograms: Set<URL> = []
    @Published public var launchingStatus: String?
    @Published public var launchingProgress: Double = 0

    @MainActor public func isLaunching(_ programURL: URL) -> Bool {
        let target = programURL.standardizedFileURL.path(percentEncoded: false)
        return launchingPrograms.contains {
            $0.standardizedFileURL.path(percentEncoded: false) == target
        }
    }

    @MainActor public func isRunning(_ programURL: URL) -> Bool {
        let target = programURL.standardizedFileURL.path(percentEncoded: false)
        return runningPrograms.contains {
            $0.standardizedFileURL.path(percentEncoded: false) == target
        }
    }

    @MainActor public func updateRunningPrograms(_ running: Set<URL>) {
        if runningPrograms != running {
            runningPrograms = running
        }
    }

    @MainActor public func beginLaunching(
        _ programURL: URL, status: String, progress: Double = 0.12
    ) {
        launchingPrograms.insert(programURL.standardizedFileURL)
        launchingStatus = status
        launchingProgress = min(max(progress, 0), 1)
    }

    @MainActor public func updateLaunchingStatus(_ status: String, progress: Double? = nil) {
        if !launchingPrograms.isEmpty {
            launchingStatus = status
            if let progress {
                launchingProgress = min(max(progress, launchingProgress), 1)
            }
        }
    }

    @MainActor public func updateLaunchingProgress(_ progress: Double) {
        if !launchingPrograms.isEmpty {
            launchingProgress = min(max(progress, launchingProgress), 1)
        }
    }

    @MainActor public func endLaunching(_ programURL: URL) {
        let target = programURL.standardizedFileURL.path(percentEncoded: false)
        launchingPrograms = launchingPrograms.filter {
            $0.standardizedFileURL.path(percentEncoded: false) != target
        }
        if launchingPrograms.isEmpty {
            launchingStatus = nil
            launchingProgress = 0
        }
    }

    public struct PinnedProgramEntry: Identifiable {
        public let pin: PinnedProgram
        public let program: Program
        public let id: String
    }

    /// All pins, each with a `Program` built for its pinned executable.
    public var pinnedPrograms: [PinnedProgramEntry] {
        return settings.pins.compactMap { pin in
            guard let url = pin.url,
                FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
            else { return nil }
            return PinnedProgramEntry(pin: pin, program: Program(url: url, bottle: self), id: "\(pin.name)//\(url)")
        }
    }

    public init(bottleUrl: URL, inFlight: Bool = false, isAvailable: Bool = false) {
        let metadataURL = bottleUrl.appending(path: "Metadata").appendingPathExtension("plist")
        self.url = bottleUrl
        self.inFlight = inFlight
        self.isAvailable = isAvailable
        self.metadataURL = metadataURL

        do {
            self.settings = try BottleSettings.decode(from: metadataURL)
        } catch {
            Logger.wineKit.error(
                "Failed to load settings for bottle `\(metadataURL.path(percentEncoded: false))`: \(error)"
            )
            // Individual stale/malformed fields now fall back on their own (see
            // `decodeResilient`), so reaching here means the file is corrupt as a
            // whole (truncated, not a plist). Preserve it before the reset-to-
            // defaults below gets persisted over it by the first settings change,
            // so a transient/partial read can't silently erase the real settings.
            let backup = metadataURL.appendingPathExtension("corrupt")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.copyItem(at: metadataURL, to: backup)
            self.settings = BottleSettings()
        }

        // Get rid of duplicates and pins that reference removed files
        var found: Set<URL> = []
        self.settings.pins = self.settings.pins.filter { pin in
            guard let url = pin.url else { return false }
            guard !found.contains(url) else { return false }
            found.insert(url)
            let urlPath = url.path(percentEncoded: false)
            let volume: URL?
            do {
                volume = try url.resourceValues(forKeys: [.volumeURLKey]).volume
            } catch {
                volume = nil
            }
            let legallyRemoved = pin.removable && volume == nil
            return FileManager.default.fileExists(atPath: urlPath) || legallyRemoved
        }
    }

    /// Encode and save the bottle settings
    private func saveSettings() {
        do {
            try settings.encode(to: self.metadataURL)
        } catch {
            Logger.wineKit.error(
                "Failed to encode settings for bottle `\(self.metadataURL.path(percentEncoded: false))`: \(error)"
            )
        }
    }

    // MARK: - Equatable

    public static func == (lhs: Bottle, rhs: Bottle) -> Bool {
        return lhs.url == rhs.url
    }

    // MARK: - Hashable

    public func hash(into hasher: inout Hasher) {
        return hasher.combine(url)
    }

    // MARK: - Identifiable

    public var id: URL {
        self.url
    }

    // MARK: - Comparable

    public static func < (lhs: Bottle, rhs: Bottle) -> Bool {
        lhs.settings.name.lowercased() < rhs.settings.name.lowercased()
    }
}

public extension Sequence where Iterator.Element == Program {
    /// Filter all pinned programs
    var pinned: [Program] {
        return self.filter({ $0.pinned })
    }

    /// Filter all unpinned programs
    var unpinned: [Program] {
        return self.filter({ !$0.pinned })
    }
}
