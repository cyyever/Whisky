//
//  BottleView.swift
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
import UniformTypeIdentifiers

enum BottleStage {
    case config
}

struct BottleView: View {
    @ObservedObject var bottle: Bottle
    @State private var path = NavigationPath()
    @State private var programLoading: Bool = false
    @State private var loadingStatus: String?
    @State private var installError: String?
    @State private var showConfigPopover: Bool = false
    @State private var addCardHovered: Bool = false

    private static let goldAccent = Color(red: 0.83, green: 0.67, blue: 0.34)
    private let gridLayout = [GridItem(.adaptive(minimum: 196, maximum: 260), spacing: 14)]

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    heroHeader

                    if programLoading || !bottle.launchingPrograms.isEmpty,
                        let statusText = loadingStatus ?? bottle.launchingStatus
                    {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text(statusText)
                                .font(.callout.weight(.medium))
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Self.goldAccent.opacity(0.45), lineWidth: 1)
                        )
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Programs")
                                .font(.headline)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(bottle.pinnedPrograms.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }

                        LazyVGrid(columns: gridLayout, alignment: .leading, spacing: 14) {
                            ForEach(bottle.pinnedPrograms, id: \.id) { pinnedProgram in
                                PinView(
                                    bottle: bottle,
                                    program: pinnedProgram.program,
                                    pin: pinnedProgram.pin,
                                    path: $path
                                )
                            }
                            addProgramCard
                        }
                    }
                }
                .padding(24)
            }
            .animation(.whiskyDefault, value: bottle.launchingPrograms.isEmpty)
            .alert(
                "menu.platformInstallFailed",
                isPresented: Binding(get: { installError != nil }, set: { if !$0 { installError = nil } })
            ) {
                Button(role: .cancel) {
                    installError = nil
                } label: {
                    Text(verbatim: "OK")
                }
            } message: {
                if let installError { Text(installError) }
            }
            .disabled(!bottle.isAvailable)
            .navigationTitle(bottle.settings.name)
            .onChange(of: bottle.settings) { oldValue, newValue in
                guard oldValue != newValue else { return }
                BottleVM.shared.bottles = BottleVM.shared.bottles
            }
            .navigationDestination(for: BottleStage.self) { _ in
                ConfigView(bottle: bottle)
            }
            .navigationDestination(for: Program.self) { program in
                ProgramView(program: program, bottle: bottle)
            }
        }
    }

    private var heroHeader: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text(bottle.settings.name)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)

                HStack(spacing: 6) {
                    runtimeBadge("Windows 11", icon: "desktopcomputer")
                    runtimeBadge("Proton 11", icon: "cpu")
                    runtimeBadge("x87-JIT", icon: "bolt.fill", tinted: true)
                }
            }

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                Button {
                    bottle.openCDrive()
                } label: {
                    Label("button.cDrive", systemImage: "folder")
                        .font(.callout)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .accessibilityIdentifier("bottle.cDrive")

                Button {
                    showConfigPopover.toggle()
                } label: {
                    Label("tab.config", systemImage: "slider.horizontal.3")
                        .font(.callout)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .popover(isPresented: $showConfigPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("tab.config")
                            .font(.headline)
                        Toggle(isOn: $bottle.settings.followSystemProxy) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("config.followSystemProxy")
                                    .font(.callout.weight(.medium))
                                Text("config.followSystemProxy.info")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                    }
                    .padding(16)
                    .frame(width: 320)
                }
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }

    private func runtimeBadge(_ label: String, icon: String, tinted: Bool = false) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
            Text(verbatim: label)
                .font(.caption2.weight(.medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            Capsule()
                .fill(tinted ? Self.goldAccent.opacity(0.16) : Color.primary.opacity(0.07))
        )
        .foregroundStyle(tinted ? Self.goldAccent : .secondary)
    }

    private var addProgramCard: some View {
        Menu {
            Section("menu.installPlatform") {
                ForEach(GamingPlatform.all) { platform in
                    Button {
                        install(platform)
                    } label: {
                        Label {
                            Text(verbatim: platform.name)
                        } icon: {
                            Image(systemName: platform.symbol)
                        }
                    }
                    .accessibilityIdentifier("install." + platform.name)
                }
            }
            Divider()
            Button {
                runFileFromPanel()
            } label: {
                Label("menu.chooseFile", systemImage: "folder")
            }
            .accessibilityIdentifier("bottle.chooseFile")
        } label: {
            VStack(spacing: 10) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(addCardHovered ? Self.goldAccent : .secondary)
                Text("button.addProgram")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(addCardHovered ? .primary : .secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, minHeight: 142)
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.primary.opacity(addCardHovered ? 0.05 : 0.02))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        addCardHovered ? Self.goldAccent.opacity(0.55) : Color.primary.opacity(0.14),
                        style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { hovering in
            addCardHovered = hovering
        }
        .animation(.easeOut(duration: 0.15), value: addCardHovered)
        .accessibilityLabel("button.addProgram")
        .accessibilityIdentifier("bottle.installRun")
        .disabled(programLoading)
    }

    private func install(_ platform: GamingPlatform) {
        programLoading = true
        loadingStatus = String(
            format: NSLocalizedString("menu.platformInstalling", comment: ""), platform.name
        )
        Task(priority: .userInitiated) {
            do {
                try await GamingPlatformInstaller.install(platform, in: bottle)
            } catch {
                installError = error.localizedDescription
            }
            programLoading = false
            loadingStatus = nil
        }
    }

    private func runFileFromPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [
            UTType.exe,
            UTType(exportedAs: "com.microsoft.msi-installer"),
        ]
        panel.directoryURL = bottle.url.appending(path: "drive_c")
        panel.begin { result in
            guard result == .OK, let url = panel.urls.first else { return }
            programLoading = true
            Task(priority: .userInitiated) {
                let program = Program(url: url, bottle: bottle)
                if !program.pinned { program.pinned = true }
                await program.launch()
                programLoading = false
            }
        }
    }
}
