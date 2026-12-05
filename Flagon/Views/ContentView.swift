//
//  ContentView.swift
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

struct ContentView: View {
    @EnvironmentObject var bottleVM: BottleVM
    @Environment(\.colorScheme) private var colorScheme
    @Binding var showSetup: Bool

    @State private var path = NavigationPath()
    @State private var patchSkew: PatchSeriesSkew?
    @State private var programLoading: Bool = false
    @State private var loadingStatus: String?
    @State private var loadingProgress: Double?
    @State private var installError: String?
    @State private var addCardHovered: Bool = false

    private let gridLayout = [GridItem(.adaptive(minimum: 112, maximum: 124), spacing: 14)]

    private var gold: Color { FlagonTheme.gold(for: colorScheme) }

    private var availableBottles: [Bottle] {
        bottleVM.bottles.filter(\.isAvailable)
    }

    private var standaloneBottles: [Bottle] {
        availableBottles.filter { $0.pinnedPrograms.count == 1 }
    }

    private var groupedBottles: [Bottle] {
        availableBottles.filter { $0.pinnedPrograms.count > 1 }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                FlagonCanvasBackground()

                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if programLoading, let statusText = loadingStatus {
                            statusBanner(statusText)
                        }

                        LazyVGrid(columns: gridLayout, alignment: .leading, spacing: 14) {
                            ForEach(standaloneBottles) { bottle in
                                StandaloneAppCard(bottle: bottle, path: $path)
                            }
                            addProgramCard
                        }

                        ForEach(groupedBottles) { bottle in
                            SharedAppGroupView(bottle: bottle, gridLayout: gridLayout, path: $path)
                        }
                    }
                    .padding(24)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    Text(verbatim: "莫使金樽空对月")
                        .font(FlagonTheme.sealFont(size: 24))
                        .tracking(8)
                        .foregroundStyle(FlagonTheme.colophon(for: colorScheme))
                        .padding(.bottom, 14)
                        .padding(.top, 4)
                        .allowsHitTesting(false)
                }
            }
            .navigationTitle("")
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    if Locale.preferredLanguages.first?.hasPrefix("zh") == true {
                        Text(verbatim: "金樽")
                            .font(FlagonTheme.sealFont(size: 21))
                            .tracking(4)
                            .foregroundStyle(gold)
                            .padding(.leading, 4)
                    } else {
                        Text(verbatim: "Flagon")
                            .font(.custom("Copperplate-Bold", size: 17))
                            .tracking(3.6)
                            .foregroundStyle(gold)
                            .padding(.leading, 4)
                    }
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .toolbarBackground(.hidden, for: .windowToolbar)
            .navigationDestination(for: Program.self) { program in
                ProgramView(program: program, bottle: program.bottle)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            patchSkewBanner
        }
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
        .sheet(isPresented: $showSetup) {
            SetupView(showSetup: $showSetup, firstTime: false)
        }
        .handlesExternalEvents(preferring: [], allowing: ["*"])
        .onOpenURL { url in
            openExternalFile(url)
        }
        .task {
            bottleVM.loadBottles()
            if !WhiskyWineInstaller.isWhiskyWineInstalled() {
                showSetup = true
            } else {
                let bottles = bottleVM.bottles
                Task.detached(priority: .utility) {
                    Wine.prewarmBottles(bottles)
                }
            }
            patchSkew = WhiskyWineInstaller.installedPatchSeriesSkew()
        }
        .onChange(of: showSetup) {
            patchSkew = WhiskyWineInstaller.installedPatchSeriesSkew()
        }
    }

    private func statusBanner(_ statusText: String) -> some View {
        HStack(spacing: 12) {
            WineDropletIndicator(size: 22)
            Text(statusText)
                .font(FlagonTheme.titleFont(size: 13.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            if let progress = loadingProgress {
                Text("\(Int((progress * 100).rounded()))%")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(gold)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule(style: .continuous)
                            .fill(FlagonTheme.statusFill(for: colorScheme).opacity(0.84))
                    )
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(FlagonTheme.statusFill(for: colorScheme))
                WinePourOverlay(
                    progress: loadingProgress,
                    colorScheme: colorScheme,
                    mode: .banner
                )
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(gold.opacity(0.62), lineWidth: 1.15)
        )
        .shadow(
            color: gold.opacity(colorScheme == .dark ? 0.22 : 0.14),
            radius: 10,
            y: 3
        )
        .transition(.move(edge: .top).combined(with: .opacity))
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
            VStack(spacing: 6) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(addCardHovered ? gold : .secondary)
                Text("button.addProgram")
                    .font(FlagonTheme.titleFont(size: 12.5, weight: .medium))
                    .tracking(0.8)
                    .foregroundStyle(addCardHovered ? .primary : .secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 104, maxHeight: 104)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(
                        addCardHovered
                            ? gold.opacity(colorScheme == .dark ? 0.08 : 0.07)
                            : FlagonTheme.trayFill(for: colorScheme).opacity(0.55)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        addCardHovered ? gold.opacity(0.65) : FlagonTheme.trayBorder(for: colorScheme),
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
        loadingProgress = nil
        loadingStatus = String(
            format: NSLocalizedString("menu.platformInstalling", comment: ""), platform.name
        )
        Task(priority: .userInitiated) {
            do {
                let bottle = try await bottleVM.bottleForPlatform(platform)
                try await GamingPlatformInstaller.install(platform, in: bottle) { status, fraction in
                    Task { @MainActor in
                        loadingStatus = status
                        loadingProgress = fraction
                    }
                }
            } catch {
                installError = error.localizedDescription
            }
            programLoading = false
            loadingStatus = nil
            loadingProgress = nil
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
        panel.begin { result in
            guard result == .OK, let url = panel.urls.first else { return }
            openExternalFile(url)
        }
    }

    private func openExternalFile(_ url: URL) {
        programLoading = true
        loadingProgress = nil
        loadingStatus = url.lastPathComponent
        Task(priority: .userInitiated) {
            do {
                let bottle = try await bottleVM.bottleForExternalFile(url)
                let program = Program(url: url, bottle: bottle)
                if !program.pinned { program.pinned = true }
                await program.launch()
            } catch {
                installError = error.localizedDescription
            }
            programLoading = false
            loadingStatus = nil
            loadingProgress = nil
        }
    }

    @ViewBuilder
    var patchSkewBanner: some View {
        if let skew = patchSkew {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("main.wineSkew.title")
                        .fontWeight(.medium)
                    Text("main.wineSkew.detail")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(verbatim: "\(skew.installedDescription) ≠ \(skew.expected)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(FlagonTheme.statusFill(for: colorScheme))
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(FlagonTheme.trayBorder(for: colorScheme))
                    .frame(height: 0.75)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("banner.wineSkew")
        }
    }
}

private struct StandaloneAppCard: View {
    @ObservedObject var bottle: Bottle
    @Binding var path: NavigationPath

    var body: some View {
        if let pinnedProgram = bottle.pinnedPrograms.first {
            PinView(
                bottle: bottle,
                program: pinnedProgram.program,
                pin: pinnedProgram.pin,
                path: $path
            )
            .onChange(of: bottle.settings.pins.count) {
                BottleVM.shared.objectWillChange.send()
            }
        }
    }
}

private struct SharedAppGroupView: View {
    @ObservedObject var bottle: Bottle
    @Environment(\.colorScheme) private var colorScheme
    let gridLayout: [GridItem]
    @Binding var path: NavigationPath

    private var groupTitle: String {
        bottle.pinnedPrograms.first?.pin.name ?? bottle.settings.name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(groupTitle, systemImage: "link")
                .font(.system(size: 12, weight: .medium, design: .serif))
                .foregroundStyle(FlagonTheme.gold(for: colorScheme).opacity(0.85))

            LazyVGrid(columns: gridLayout, alignment: .leading, spacing: 14) {
                ForEach(bottle.pinnedPrograms, id: \.id) { pinnedProgram in
                    PinView(
                        bottle: bottle,
                        program: pinnedProgram.program,
                        pin: pinnedProgram.pin,
                        path: $path
                    )
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(FlagonTheme.trayFill(for: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(FlagonTheme.trayBorder(for: colorScheme), lineWidth: 0.75)
        )
        .onChange(of: bottle.settings.pins.count) {
            BottleVM.shared.objectWillChange.send()
        }
    }
}
