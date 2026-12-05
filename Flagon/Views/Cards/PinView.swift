//
//  PinView.swift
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

struct PinView: View {
    @ObservedObject var bottle: Bottle
    @ObservedObject var program: Program
    @State var pin: PinnedProgram  // swiftlint:disable:this private_swiftui_state
    @Binding var path: NavigationPath
    @Environment(\.colorScheme) private var colorScheme

    @State private var image: Image?
    @State private var showRenameSheet = false
    @State private var name: String = ""
    @State private var pulse = false
    @State private var launchStartDate: Date = .now
    @State private var isHovered = false
    @State private var isDropTargeted = false

    private var gold: Color { FlagonTheme.gold(for: colorScheme) }

    private var isLaunching: Bool {
        bottle.isLaunching(program.url)
    }

    private var isRunning: Bool {
        !isLaunching && bottle.isRunning(program.url)
    }

    var body: some View {
        Button {
            guard !isLaunching && !isRunning else { return }
            program.run()
        } label: {
            VStack(alignment: .center, spacing: 8) {
                ZStack {
                    if isRunning {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(FlagonTheme.runningIconFill(for: colorScheme))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(gold.opacity(0.65), lineWidth: 1)
                            )
                            .shadow(
                                color: gold.opacity(colorScheme == .dark ? 0.38 : 0.22),
                                radius: 7,
                                y: 1
                            )
                    }
                    if let image {
                        image
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 46, height: 46)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .scaleEffect(isLaunching ? 0.92 : 1.0)
                            .opacity(isLaunching ? 0.78 : 1.0)
                    } else {
                        Image(systemName: "app.dashed")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(isRunning ? gold : .secondary)
                            .frame(width: 46, height: 46)
                    }
                }
                .frame(width: 56, height: 56)

                VStack(alignment: .center, spacing: 2) {
                    Text(name)
                        .font(FlagonTheme.titleFont(size: 15, weight: .semibold))
                        .tracking(0.8)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if isLaunching {
                        Text(bottle.launchingStatus ?? String(localized: "launch.startingShort"))
                            .font(FlagonTheme.captionFont(size: 11.5))
                            .foregroundStyle(gold)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .id(bottle.launchingStatus ?? "starting")
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
                .animation(.easeInOut(duration: 0.22), value: bottle.launchingStatus)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: 132, maxHeight: 132, alignment: .center)
            .overlay(alignment: .topTrailing) {
                if isLaunching {
                    Text("\(Int((bottle.launchingProgress * 100).rounded()))%")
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
                } else if isRunning {
                    Circle()
                        .fill(Color(red: 0.30, green: 0.82, blue: 0.52))
                        .frame(width: 8, height: 8)
                        .shadow(color: Color(red: 0.30, green: 0.82, blue: 0.52).opacity(0.7), radius: 3)
                        .padding(.top, 10)
                        .padding(.trailing, 10)
                }
            }
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(FlagonTheme.cardFill(for: colorScheme))
                    if isRunning {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(FlagonTheme.runningCardFill(for: colorScheme))
                            .transition(.opacity)
                    }
                    if isLaunching {
                        WinePourOverlay(
                            progress: bottle.launchingProgress,
                            colorScheme: colorScheme,
                            mode: .cardBackground,
                            syncedStartDate: launchStartDate
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .transition(.opacity)
                    }
                }
            )
            .overlay {
                if isLaunching {
                    WinePourOverlay(
                        progress: bottle.launchingProgress,
                        colorScheme: colorScheme,
                        mode: .cardForeground,
                        syncedStartDate: launchStartDate
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .transition(.opacity)
                }
            }
            .overlay(
                Group {
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(gold, lineWidth: 2)
                    } else if isLaunching {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(gold.opacity(pulse ? 0.45 : 0.95), lineWidth: 1.45)
                    } else if isRunning {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(gold.opacity(0.75), lineWidth: 1.25)
                    } else if isHovered {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(gold.opacity(0.60), lineWidth: 1.15)
                    } else {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(FlagonTheme.cardBorder(for: colorScheme), lineWidth: 0.85)
                    }
                }
            )
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(FlagonTheme.cardFill(for: colorScheme).opacity(0.92))
                        .overlay {
                            Label("Run with \(name)", systemImage: "arrow.down.doc")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(gold)
                                .padding(.horizontal, 10)
                        }
                }
            }
            .shadow(
                color: isLaunching
                    ? gold.opacity(colorScheme == .dark ? (pulse ? 0.22 : 0.42) : (pulse ? 0.14 : 0.28))
                    : Color(red: 0.06, green: 0.04, blue: 0.02).opacity(
                        isHovered ? (colorScheme == .dark ? 0.36 : 0.14) : (colorScheme == .dark ? 0.22 : 0.06)
                    ),
                radius: isLaunching ? (pulse ? 8 : 14) : (isHovered ? 12 : 4),
                y: isLaunching ? 3 : (isHovered ? 5 : 2)
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .scaleEffect((!isLaunching && !isRunning && isHovered) || isDropTargeted ? 1.01 : 1.0)
        .animation(.easeOut(duration: 0.16), value: isHovered)
        .animation(.easeOut(duration: 0.16), value: isDropTargeted)
        .animation(.whiskyDefault, value: isLaunching)
        .animation(.whiskyDefault, value: isRunning)
        .onHover { hovering in
            isHovered = hovering
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
        .onChange(of: isLaunching, initial: true) { _, launching in
            if launching {
                launchStartDate = .now
                withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            } else {
                withAnimation(.easeOut(duration: 0.2)) {
                    pulse = false
                }
            }
        }
        .contextMenu {
            if isRunning {
                Button("Stop \(name)", systemImage: "stop.fill", role: .destructive) {
                    try? Wine.killBottle(bottle: bottle)
                    bottle.updateRunningPrograms([])
                }
                .labelStyle(.titleAndIcon)

                Divider()
            }

            ProgramMenuView(program: program, path: $path)

            Divider()

            Button("Run File with \(name)…", systemImage: "doc.badge.plus") {
                runCompanionFileFromPanel()
            }
            .labelStyle(.titleAndIcon)

            Divider()

            Button("button.rename", systemImage: "pencil.line") {
                showRenameSheet.toggle()
            }
            .labelStyle(.titleAndIcon)
            Button("button.showInFinder", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([program.url])
            }
            .labelStyle(.titleAndIcon)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(name)
        .accessibilityIdentifier("pin." + (pin.url?.lastPathComponent ?? pin.name))
        .accessibilityAction {
            guard !isLaunching && !isRunning else { return }
            program.run()
        }
        .accessibilityAction(named: Text("button.rename")) {
            showRenameSheet.toggle()
        }
        .accessibilityAction(named: Text("button.showInFinder")) {
            NSWorkspace.shared.activateFileViewerSelecting([program.url])
        }
        .sheet(isPresented: $showRenameSheet) {
            RenameView("rename.pin.title", name: name) { newName in
                name = newName
            }
        }
        .task {
            name = pin.name
            guard let peFile = program.peFile else { return }
            let task = Task.detached {
                guard let image = peFile.bestIcon() else { return nil as Image? }
                return Image(nsImage: image)
            }
            self.image = await task.value
        }
        .onChange(of: name) {
            if let index = bottle.settings.pins.firstIndex(where: {
                let exists = FileManager.default.fileExists(atPath: pin.url?.path(percentEncoded: false) ?? "")
                return $0.url == pin.url && exists
            }) {
                bottle.settings.pins[index].name = name
            }
        }
    }

    private func runCompanionFileFromPanel() {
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
            launchCompanion(url)
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) })
        else { return false }

        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            guard let data = item as? Data,
                let url = URL(dataRepresentation: data, relativeTo: nil)
            else { return }
            let ext = url.pathExtension.lowercased()
            guard ext == "exe" || ext == "msi" || ext == "bat" else { return }
            Task { @MainActor in
                launchCompanion(url)
            }
        }
        return true
    }

    private func launchCompanion(_ url: URL) {
        let companion = Program(url: url, bottle: bottle)
        if shouldAutoPinCompanion(url) && !companion.pinned {
            companion.pinned = true
            BottleVM.shared.objectWillChange.send()
        }
        companion.run()
    }

    private func shouldAutoPinCompanion(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "exe" else { return false }
        let lower = url.deletingPathExtension().lastPathComponent.lowercased()
        let transientTokens = ["setup", "install", "patch", "update", "unins"]
        return !transientTokens.contains { lower.contains($0) }
    }
}
