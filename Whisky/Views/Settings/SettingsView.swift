//
//  SettingsView.swift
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

import SwiftUI

struct SettingsView: View {
    @AppStorage("killOnTerminate") var killOnTerminate = true
    @ObservedObject private var bottleVM = BottleVM.shared
    @Environment(\.colorScheme) private var colorScheme

    private var followSystemProxy: Binding<Bool> {
        Binding(
            get: {
                bottleVM.bottles.first(where: \.isAvailable)?.settings.followSystemProxy ?? true
            },
            set: { newValue in
                for bottle in bottleVM.bottles where bottle.isAvailable {
                    bottle.settings.followSystemProxy = newValue
                }
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                Toggle("Stop apps when quitting Flagon", isOn: $killOnTerminate)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                Divider()
                    .opacity(0.4)
                    .padding(.horizontal, 16)
                Toggle("config.followSystemProxy", isOn: followSystemProxy)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            }
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(FlagonTheme.cardFill(for: colorScheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(FlagonTheme.cardBorder(for: colorScheme), lineWidth: 0.85)
            )
        }
        .padding(20)
        .background(FlagonCanvasBackground())
        .tint(FlagonTheme.goldAccent)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: ViewWidth.small)
    }
}

#Preview {
    SettingsView()
}
