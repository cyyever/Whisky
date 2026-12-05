//
//  SemanticVersion.swift
//  Flagon
//
//  This file is part of Flagon (derived from Whisky).
//
//  Flagon is free software: you can redistribute it and/or modify it under the terms
//  of the GNU General Public License as published by the Free Software Foundation,
//  either version 3 of the License, or (at your option) any later version.
//
//  Flagon is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
//  without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
//  See the GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License along with Flagon.
//  If not, see https://www.gnu.org/licenses/.
//

import Foundation

/// Lightweight semantic version matching the on-disk plist schema (`major`, `minor`, `patch`,
/// `preRelease`, `build`) used by `Metadata.plist`, `BottleVM.plist`, and `WhiskyWineVersion.plist`.
public struct SemanticVersion: Codable, Comparable, Hashable, Sendable, CustomStringConvertible {
    public var major: Int
    public var minor: Int
    public var patch: Int
    public var preRelease: String
    public var build: String

    public init(
        _ major: Int,
        _ minor: Int,
        _ patch: Int,
        _ preRelease: String = "",
        _ build: String = ""
    ) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.preRelease = preRelease
        self.build = build
    }

    public var description: String {
        var result = "\(major).\(minor).\(patch)"
        if !preRelease.isEmpty { result += "-\(preRelease)" }
        if !build.isEmpty { result += "+\(build)" }
        return result
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        if lhs.preRelease.isEmpty != rhs.preRelease.isEmpty {
            return !lhs.preRelease.isEmpty
        }
        return lhs.preRelease < rhs.preRelease
    }
}
