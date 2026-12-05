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

import Metal
import MetalKit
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
    @State private var isHovered = false
    @State private var isDropTargeted = false

    private var gold: Color { FlagonTheme.gold(for: colorScheme) }

    private var isLaunching: Bool {
        bottle.isLaunching(program.url)
    }

    var body: some View {
        Button {
            guard !isLaunching else { return }
            program.run()
        } label: {
            VStack(alignment: .center, spacing: 6) {
                ZStack {
                    if let image {
                        image
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 40, height: 40)
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .scaleEffect(isLaunching ? 0.94 : 1.0)
                    } else {
                        Image(systemName: "app.dashed")
                            .font(.system(size: 26, weight: .light))
                            .foregroundStyle(.secondary)
                            .frame(width: 40, height: 40)
                    }
                }
                .frame(width: 48, height: 48)

                VStack(alignment: .center, spacing: 1) {
                    Text(name)
                        .font(FlagonTheme.titleFont(size: 14, weight: .semibold))
                        .tracking(0.8)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if isLaunching {
                        Text(bottle.launchingStatus ?? String(localized: "launch.startingShort"))
                            .font(FlagonTheme.captionFont(size: 11))
                            .foregroundStyle(gold)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .id(bottle.launchingStatus ?? "starting")
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
                .animation(.easeInOut(duration: 0.22), value: bottle.launchingStatus)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 104, maxHeight: 104, alignment: .center)
            .overlay(alignment: .topTrailing) {
                if isLaunching {
                    Text("\(Int((bottle.launchingProgress * 100).rounded()))%")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(gold.opacity(0.85))
                        .padding(.top, 8)
                        .padding(.trailing, 9)
                }
            }
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(FlagonTheme.cardFill(for: colorScheme))
                    if isLaunching {
                        WinePourOverlay(
                            progress: bottle.launchingProgress,
                            colorScheme: colorScheme
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .transition(.opacity)
                    }
                }
            )
            .overlay(
                Group {
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(gold, lineWidth: 2)
                    } else if isLaunching {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(gold.opacity(pulse ? 0.35 : 0.88), lineWidth: 1.35)
                    } else if isHovered {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(gold.opacity(0.60), lineWidth: 1.15)
                    } else {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(FlagonTheme.cardBorder(for: colorScheme), lineWidth: 0.85)
                    }
                }
            )
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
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
                color: Color(red: 0.06, green: 0.04, blue: 0.02).opacity(
                    isHovered ? (colorScheme == .dark ? 0.36 : 0.14) : (colorScheme == .dark ? 0.22 : 0.06)
                ),
                radius: isHovered ? 12 : 4,
                y: isHovered ? 5 : 2
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovered || isDropTargeted ? 1.01 : 1.0)
        .animation(.easeOut(duration: 0.16), value: isHovered)
        .animation(.easeOut(duration: 0.16), value: isDropTargeted)
        .animation(.whiskyDefault, value: isLaunching)
        .onHover { hovering in
            isHovered = hovering
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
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

/// Hardware-accelerated Metal fluid shader ("斟酒") driven by real launch progress (0...1).
/// Compiles `WinePourShader.metal` at runtime via `MTLDevice.makeLibrary(source:)` so the app
/// requires no offline Xcode Metal toolchain at build time.
private struct WinePourOverlay: View {
    let progress: Double
    let colorScheme: ColorScheme

    @State private var startDate: Date = .now
    @State private var fromProgress: Double = 0
    @State private var toProgress: Double = 0
    @State private var progressChangedAt: Date = .now

    var body: some View {
        WinePourMetalView(
            startDate: startDate,
            fromProgress: fromProgress,
            toProgress: toProgress,
            progressChangedAt: progressChangedAt,
            darkMode: colorScheme == .dark
        )
        .onAppear {
            let now = Date.now
            startDate = now
            fromProgress = 0
            toProgress = progress
            progressChangedAt = now
        }
        .onChange(of: progress) { _, newValue in
            let now = Date.now
            let t = min(1.0, max(0.0, now.timeIntervalSince(progressChangedAt) / 0.55))
            let eased = 1.0 - pow(1.0 - t, 3.0)
            fromProgress = fromProgress + (toProgress - fromProgress) * eased
            toProgress = newValue
            progressChangedAt = now
        }
        .allowsHitTesting(false)
    }
}

private struct WinePourUniforms {
    var size: SIMD2<Float>
    var time: Float
    var progress: Float
    var darkMode: Float
    var pad: Float = 0
}

@MainActor
private enum WinePourMetalResources {
    static let device: MTLDevice? = MTLCreateSystemDefaultDevice()
    static let commandQueue: MTLCommandQueue? = device?.makeCommandQueue()
    static let pipelineState: MTLRenderPipelineState? = {
        guard
            let device,
            let url = Bundle.main.url(forResource: "WinePourShader", withExtension: "metal"),
            let source = try? String(contentsOf: url, encoding: .utf8),
            let library = try? device.makeLibrary(source: source, options: nil),
            let vertexFn = library.makeFunction(name: "winePourVertex"),
            let fragmentFn = library.makeFunction(name: "winePourFragment")
        else {
            return nil
        }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertexFn
        desc.fragmentFunction = fragmentFn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        return try? device.makeRenderPipelineState(descriptor: desc)
    }()
}

private struct WinePourMetalView: NSViewRepresentable {
    let startDate: Date
    let fromProgress: Double
    let toProgress: Double
    let progressChangedAt: Date
    let darkMode: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: WinePourMetalResources.device)
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColorMake(0, 0, 0, 0)
        view.layer?.isOpaque = false
        view.preferredFramesPerSecond = 60
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        view.delegate = context.coordinator
        updateCoordinator(context.coordinator)
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        updateCoordinator(context.coordinator)
    }

    private func updateCoordinator(_ coordinator: Coordinator) {
        coordinator.startDate = startDate
        coordinator.fromProgress = fromProgress
        coordinator.toProgress = toProgress
        coordinator.progressChangedAt = progressChangedAt
        coordinator.darkMode = darkMode
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        var startDate: Date = .now
        var fromProgress: Double = 0
        var toProgress: Double = 0
        var progressChangedAt: Date = .now
        var darkMode: Bool = false

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard
                let pipeline = WinePourMetalResources.pipelineState,
                let queue = WinePourMetalResources.commandQueue,
                let pass = view.currentRenderPassDescriptor,
                let drawable = view.currentDrawable,
                let cmd = queue.makeCommandBuffer(),
                let enc = cmd.makeRenderCommandEncoder(descriptor: pass)
            else {
                return
            }

            let now = Date.now
            let elapsed = Float(now.timeIntervalSince(startDate))
            let t = min(1.0, max(0.0, now.timeIntervalSince(progressChangedAt) / 0.55))
            let eased = 1.0 - pow(1.0 - t, 3.0)
            let currentProgress = Float(fromProgress + (toProgress - fromProgress) * eased)
            let size = view.drawableSize

            var uniforms = WinePourUniforms(
                size: SIMD2<Float>(Float(size.width), Float(size.height)),
                time: elapsed,
                progress: currentProgress,
                darkMode: darkMode ? 1.0 : 0.0
            )
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<WinePourUniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
        }
    }
}
