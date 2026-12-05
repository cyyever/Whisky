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
    @State private var pendingInstall: PendingBottleInstall?
    @State private var installError: String?
    @State private var addCardHovered: Bool = false

    private struct PendingBottleInstall: Equatable {
        let title: String
        let symbol: String
        var status: String
        var progress: Double?
        let startedAt: Date
    }

    private var programLoading: Bool {
        pendingInstall != nil
    }

    private let gridLayout = [GridItem(.adaptive(minimum: 148, maximum: 168), spacing: 16)]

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
                        LazyVGrid(columns: gridLayout, alignment: .leading, spacing: 16) {
                            ForEach(standaloneBottles) { bottle in
                                StandaloneAppCard(bottle: bottle, path: $path)
                            }
                            if let pending = pendingInstall {
                                PendingInstallCard(
                                    title: pending.title,
                                    symbol: pending.symbol,
                                    status: pending.status,
                                    progress: pending.progress,
                                    startedAt: pending.startedAt
                                )
                                .transition(.scale(scale: 0.96).combined(with: .opacity))
                            }
                            addProgramCard
                        }
                        .animation(.whiskyDefault, value: pendingInstall?.title)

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
            while !Task.isCancelled {
                let bottles = bottleVM.bottles
                let snapshot = await Task.detached(priority: .utility) {
                    WineProcesses.runningPinnedURLs(for: bottles)
                }.value
                for bottle in bottles {
                    bottle.updateRunningPrograms(snapshot[bottle.url] ?? [])
                }
                try? await Task.sleep(for: .seconds(2.5))
            }
        }
        .onChange(of: showSetup) {
            patchSkew = WhiskyWineInstaller.installedPatchSeriesSkew()
        }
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
            VStack(spacing: 8) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(addCardHovered ? gold : .secondary)
                Text("button.addProgram")
                    .font(FlagonTheme.titleFont(size: 13.5, weight: .medium))
                    .tracking(0.8)
                    .foregroundStyle(addCardHovered ? .primary : .secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: 132, maxHeight: 132)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(
                        addCardHovered
                            ? gold.opacity(colorScheme == .dark ? 0.08 : 0.07)
                            : FlagonTheme.trayFill(for: colorScheme).opacity(0.55)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        addCardHovered ? gold.opacity(0.65) : FlagonTheme.trayBorder(for: colorScheme),
                        style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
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
        pendingInstall = PendingBottleInstall(
            title: platform.name,
            symbol: platform.symbol,
            status: String(format: NSLocalizedString("menu.platformInstalling", comment: ""), platform.name),
            progress: nil,
            startedAt: .now
        )
        Task(priority: .userInitiated) {
            do {
                let bottle = try await bottleVM.bottleForPlatform(platform)
                try await GamingPlatformInstaller.install(platform, in: bottle) { status, fraction in
                    Task { @MainActor in
                        pendingInstall?.status = status
                        pendingInstall?.progress = fraction
                    }
                }
            } catch {
                installError = error.localizedDescription
            }
            pendingInstall = nil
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
        let name = url.deletingPathExtension().lastPathComponent
        pendingInstall = PendingBottleInstall(
            title: name,
            symbol: "app.dashed",
            status: String(localized: "launch.startingShort"),
            progress: nil,
            startedAt: .now
        )
        Task(priority: .userInitiated) {
            do {
                let bottle = try await bottleVM.bottleForExternalFile(url)
                let program = Program(url: url, bottle: bottle)
                if !program.pinned { program.pinned = true }
                pendingInstall = nil
                await program.launch()
            } catch {
                installError = error.localizedDescription
                pendingInstall = nil
            }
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

private struct PendingInstallCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var pulse = false

    let title: String
    let symbol: String
    let status: String
    let progress: Double?
    let startedAt: Date

    private var gold: Color { FlagonTheme.gold(for: colorScheme) }

    var body: some View {
        VStack(alignment: .center, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(gold.opacity(0.85))
                .frame(width: 56, height: 56)
                .opacity(0.76)

            VStack(alignment: .center, spacing: 2) {
                Text(title)
                    .font(FlagonTheme.titleFont(size: 15, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(status)
                    .font(FlagonTheme.captionFont(size: 11.5))
                    .foregroundStyle(gold)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, minHeight: 132, maxHeight: 132, alignment: .center)
        .overlay(alignment: .topTrailing) {
            if let progress {
                Text("\(Int((progress * 100).rounded()))%")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(gold)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(FlagonTheme.cardFill(for: colorScheme).opacity(0.82))
                    )
                    .padding(.top, 8)
                    .padding(.trailing, 9)
            }
        }
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(FlagonTheme.cardFill(for: colorScheme))
                WinePourOverlay(
                    progress: progress,
                    colorScheme: colorScheme,
                    mode: .cardBackground,
                    syncedStartDate: startedAt
                )
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        )
        .overlay {
            WinePourOverlay(
                progress: progress,
                colorScheme: colorScheme,
                mode: .cardForeground,
                syncedStartDate: startedAt
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(gold.opacity(pulse ? 0.45 : 0.95), lineWidth: 1.45)
        )
        .shadow(
            color: gold.opacity(colorScheme == .dark ? (pulse ? 0.22 : 0.42) : (pulse ? 0.14 : 0.28)),
            radius: pulse ? 8 : 14,
            y: 3
        )
        .onAppear {
            withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                pulse = true
            }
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
