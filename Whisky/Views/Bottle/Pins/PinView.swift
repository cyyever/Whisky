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

struct PinView: View {
    @ObservedObject var bottle: Bottle
    @ObservedObject var program: Program
    @State var pin: PinnedProgram  // swiftlint:disable:this private_swiftui_state
    @Binding var path: NavigationPath

    @State private var image: Image?
    @State private var showRenameSheet = false
    @State private var name: String = ""
    @State private var pulse = false
    @State private var isHovered = false

    private static let goldAccent = Color(red: 0.83, green: 0.67, blue: 0.34)

    private var isLaunching: Bool {
        bottle.isLaunching(program.url)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                        .frame(width: 52, height: 52)

                    if let image {
                        image
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 38, height: 38)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    } else {
                        Image(systemName: "app.dashed")
                            .font(.system(size: 26, weight: .light))
                            .foregroundStyle(.secondary)
                    }

                    if isLaunching {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(.ultraThinMaterial)
                            .frame(width: 52, height: 52)
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            isLaunching ? Self.goldAccent.opacity(pulse ? 0.35 : 0.9) : Color.primary.opacity(0.08),
                            lineWidth: isLaunching ? 1.5 : 0.75
                        )
                )

                Spacer(minLength: 4)

                Menu {
                    ProgramMenuView(program: program, path: $path)
                    Divider()
                    Button("button.rename", systemImage: "pencil.line") {
                        showRenameSheet.toggle()
                    }
                    Button("button.showInFinder", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([program.url])
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(Color.primary.opacity(isHovered ? 0.08 : 0.0))
                        )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .opacity(isHovered ? 1.0 : 0.45)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(
                    isLaunching
                        ? (bottle.launchingStatus ?? String(localized: "launch.startingShort"))
                        : program.url.lastPathComponent
                )
                .font(.caption)
                .foregroundStyle(isLaunching ? Self.goldAccent : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            }

            HStack {
                Spacer()
                Button {
                    guard !isLaunching else { return }
                    program.run()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isLaunching ? "hourglass" : "play.fill")
                            .font(.system(size: 10, weight: .bold))
                        Text(isLaunching ? String(localized: "launch.startingShort") : "Play")
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(
                        Capsule()
                            .fill(
                                isLaunching
                                    ? Self.goldAccent.opacity(0.22)
                                    : (isHovered ? Self.goldAccent : Color.primary.opacity(0.09))
                            )
                    )
                    .foregroundStyle(isHovered && !isLaunching ? Color.black.opacity(0.88) : Color.primary)
                }
                .buttonStyle(.plain)
                .disabled(isLaunching)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 142, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isLaunching
                        ? Self.goldAccent.opacity(0.65)
                        : (isHovered ? Self.goldAccent.opacity(0.45) : Color.primary.opacity(0.09)),
                    lineWidth: isHovered || isLaunching ? 1.25 : 0.75
                )
        )
        .shadow(color: Color.black.opacity(isHovered ? 0.14 : 0.05), radius: isHovered ? 10 : 4, y: isHovered ? 4 : 2)
        .scaleEffect(isHovered ? 1.01 : 1.0)
        .animation(.easeOut(duration: 0.16), value: isHovered)
        .animation(.whiskyDefault, value: isLaunching)
        .onHover { hovering in
            isHovered = hovering
        }
        .onChange(of: isLaunching, initial: true) { _, launching in
            if launching {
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
            ProgramMenuView(program: program, path: $path)

            Button("button.rename", systemImage: "pencil.line") {
                showRenameSheet.toggle()
            }
            .labelStyle(.titleAndIcon)
            Button("button.showInFinder", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([program.url])
            }
            .labelStyle(.titleAndIcon)
        }
        .onTapGesture(count: 2) {
            guard !isLaunching else { return }
            program.run()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(name)
        .accessibilityIdentifier("pin." + (pin.url?.lastPathComponent ?? pin.name))
        .accessibilityAction {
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
}
