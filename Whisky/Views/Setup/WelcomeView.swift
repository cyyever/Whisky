//
//  WelcomeView.swift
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

struct WelcomeView: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var rosettaInstalled: Bool?
    @Binding var path: [SetupStage]
    @Binding var showSetup: Bool
    var firstTime: Bool

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 8) {
                if let appIcon = NSApp.applicationIconImage {
                    Image(nsImage: appIcon)
                        .resizable()
                        .frame(width: 64, height: 64)
                        .shadow(color: Color.black.opacity(0.25), radius: 10, y: 4)
                }

                Text(firstTime ? "setup.welcome" : "setup.title")
                    .font(.system(.title2, design: .serif).weight(.semibold))
                Text(firstTime ? "setup.welcome.subtitle" : "setup.subtitle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            InstallStatusView(isInstalled: $rosettaInstalled, name: "Rosetta")
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(FlagonTheme.cardFill(for: colorScheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(FlagonTheme.cardBorder(for: colorScheme), lineWidth: 0.85)
                )
                .onAppear {
                    checkInstallStatus()
                }

            Spacer(minLength: 0)

            HStack {
                if let rosettaInstalled {
                    if !rosettaInstalled {
                        Button("setup.quit") {
                            exit(0)
                        }
                        .keyboardShortcut(.cancelAction)
                    }
                    Spacer()
                    Button(rosettaInstalled ? "setup.done" : "setup.next") {
                        if !rosettaInstalled {
                            path.append(.rosetta)
                            return
                        }

                        showSetup = false
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 420, height: 270)
    }

    func checkInstallStatus() {
        rosettaInstalled = Rosetta2.isRosettaInstalled
    }
}

struct InstallStatusView: View {
    @Binding var isInstalled: Bool?
    @State var name: String  // swiftlint:disable:this private_swiftui_state
    @State private var text = String(localized: "setup.install.checking")

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let installed = isInstalled {
                    Circle()
                        .fill(installed ? Color(red: 0.37, green: 0.56, blue: 0.45) : Color.red.opacity(0.85))
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .frame(width: 10, height: 10)
            Text(String(format: text, name))
                .font(.callout)
            Spacer()
        }
        .onChange(of: isInstalled) {
            if let installed = isInstalled {
                if installed {
                    text = String(localized: "setup.install.installed")
                } else {
                    text = String(localized: "setup.install.notInstalled")
                }
            } else {
                text = String(localized: "setup.install.checking")
            }
        }
    }
}
