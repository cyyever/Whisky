//
//  Constants.swift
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

import AppKit
import CoreText
import Foundation
import SwiftUI

enum ViewWidth {
    static let small: Double = 400
    static let medium: Double = 500
    static let large: Double = 600
}

/// Warm Craft design tokens inspired by Flagon's antiqued gilded-bronze zun icon.
enum FlagonTheme {
    /// Primary antique gilded-bronze accent.
    static let goldAccent = Color(red: 0.79, green: 0.63, blue: 0.34)

    /// Cached CoreText descriptor for the bundled Zhongshan Seal Script subset (JFZSKSealScript, SIL OFL 1.1).
    @MainActor
    private static let sealFontDescriptor: CTFontDescriptor? = {
        guard let data = NSDataAsset(name: "FlagonSeal")?.data else { return nil }
        return CTFontManagerCreateFontDescriptorFromData(data as CFData)
    }()

    @MainActor
    static func sealFont(size: CGFloat) -> Font {
        if let desc = sealFontDescriptor {
            return Font(CTFontCreateWithFontDescriptor(desc, size, nil))
        }
        return .system(size: size, weight: .regular, design: .serif)
    }

    static func gold(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.82, green: 0.66, blue: 0.36)
            : Color(red: 0.62, green: 0.46, blue: 0.19)
    }

    static func canvasBase(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.09, green: 0.082, blue: 0.072)
            : Color(red: 0.957, green: 0.937, blue: 0.898)
    }

    static func canvasGlow(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.22, green: 0.175, blue: 0.115).opacity(0.42)
            : Color(red: 0.995, green: 0.984, blue: 0.955).opacity(0.85)
    }

    static func cardFill(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.142, green: 0.128, blue: 0.112).opacity(0.86)
            : Color(red: 0.992, green: 0.980, blue: 0.955).opacity(0.92)
    }

    static func cardBorder(for scheme: ColorScheme) -> LinearGradient {
        if scheme == .dark {
            return LinearGradient(
                colors: [
                    Color(red: 0.92, green: 0.84, blue: 0.68).opacity(0.18),
                    Color(red: 0.92, green: 0.84, blue: 0.68).opacity(0.05),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        } else {
            return LinearGradient(
                colors: [
                    Color(red: 0.68, green: 0.60, blue: 0.48).opacity(0.28),
                    Color(red: 0.68, green: 0.60, blue: 0.48).opacity(0.16),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    static func trayFill(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.115, green: 0.104, blue: 0.090).opacity(0.68)
            : Color(red: 0.920, green: 0.890, blue: 0.835).opacity(0.55)
    }

    static func trayBorder(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.85, green: 0.74, blue: 0.54).opacity(0.14)
            : Color(red: 0.62, green: 0.53, blue: 0.39).opacity(0.24)
    }

    static func statusFill(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.16, green: 0.14, blue: 0.115).opacity(0.9)
            : Color(red: 0.985, green: 0.970, blue: 0.935).opacity(0.95)
    }
}

/// Tactile warm-ink / antique-parchment window surface with a whisper-fine procedural grain.
struct FlagonCanvasBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            FlagonTheme.canvasBase(for: colorScheme)

            RadialGradient(
                colors: [FlagonTheme.canvasGlow(for: colorScheme), .clear],
                center: .init(x: 0.5, y: 0.0),
                startRadius: 20,
                endRadius: 560
            )

            Canvas { context, size in
                var seed: UInt64 = 0x5EED_CAFE_1234_5678
                let step: CGFloat = 14
                let cols = Int(ceil(size.width / step))
                let rows = Int(ceil(size.height / step))
                let grainColor =
                    colorScheme == .dark
                    ? Color(red: 0.95, green: 0.88, blue: 0.72)
                    : Color(red: 0.36, green: 0.28, blue: 0.18)

                for row in 0..<rows {
                    for col in 0..<cols {
                        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                        let v = Double((seed >> 33) & 0xFF) / 255.0
                        guard v > 0.72 else { continue }
                        let dx = CGFloat((seed >> 17) & 0xF) * 0.8
                        let dy = CGFloat((seed >> 21) & 0xF) * 0.8
                        let rect = CGRect(
                            x: CGFloat(col) * step + dx,
                            y: CGFloat(row) * step + dy,
                            width: 1.0,
                            height: 1.0
                        )
                        context.fill(
                            Path(rect),
                            with: .color(grainColor.opacity((v - 0.72) * 0.095))
                        )
                    }
                }
            }
            .drawingGroup()
            .allowsHitTesting(false)
        }
        .ignoresSafeArea()
    }
}
