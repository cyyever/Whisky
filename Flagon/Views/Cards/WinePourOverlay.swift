//
//  WinePourOverlay.swift
//  Flagon
//
//  Hardware-accelerated Metal fluid & wine-droplet ("斟酒") overlays and vector droplet
//  activity badge shared across launch cards, download banners, and toolbars.
//

import Metal
import MetalKit
import SwiftUI
import os.log

enum WinePourMode: Float {
    /// Volumetric amber wine pool, crisp waves, caustics, and glossy rising bubbles behind card content.
    case cardBackground = 0
    /// Foreground sculpted 3D falling wine teardrops ("酒滴"), pouring lip pinch-off, and impact splashes.
    case cardForeground = 1
    /// Wide horizontal progress wave + falling wine droplets for status & download banners.
    case banner = 2
}

/// Hardware-accelerated Metal fluid shader ("斟酒") driven by real launch/download progress (`0...1`)
/// or `nil` for continuous indeterminate pouring. Compiles `WinePourShader.metal` at runtime via
/// `MTLDevice.makeLibrary(source:)` so the app requires no offline Xcode Metal toolchain at build time.
struct WinePourOverlay: View {
    /// Determinate progress in `0...1`, or `nil` for indeterminate wave/droplet motion (banner mode).
    let progress: Double?
    let colorScheme: ColorScheme
    let mode: WinePourMode
    /// Optional shared start timestamp so paired background + foreground layers stay phase-locked.
    var syncedStartDate: Date?

    @State private var localStartDate: Date = .now
    @State private var fromProgress: Double = 0
    @State private var toProgress: Double = 0
    @State private var progressChangedAt: Date = .now

    private var effectiveStartDate: Date {
        syncedStartDate ?? localStartDate
    }

    var body: some View {
        WinePourMetalView(
            startDate: effectiveStartDate,
            fromProgress: fromProgress,
            toProgress: toProgress,
            isIndeterminate: progress == nil,
            progressChangedAt: progressChangedAt,
            darkMode: colorScheme == .dark,
            mode: mode
        )
        .onAppear {
            let now = Date.now
            localStartDate = now
            let initial = progress ?? 0
            fromProgress = mode == .banner ? initial : 0
            toProgress = initial
            progressChangedAt = now
        }
        .onChange(of: progress) { _, newValue in
            guard let newValue else { return }
            let now = Date.now
            let t = min(1.0, max(0.0, now.timeIntervalSince(progressChangedAt) / 0.45))
            let eased = 1.0 - pow(1.0 - t, 3.0)
            fromProgress = fromProgress + (toProgress - fromProgress) * eased
            toProgress = newValue
            progressChangedAt = now
        }
        .allowsHitTesting(false)
    }
}

/// Crisp miniature 60fps gilded wine-droplet & ripple emblem replacing generic macOS spinners
/// in download status banners and toolbars.
struct WineDropletIndicator: View {
    @Environment(\.colorScheme) private var colorScheme
    var size: CGFloat = 20

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let phase = (t * 1.15).truncatingRemainder(dividingBy: 1.0)
            Canvas { ctx, canvasSize in
                let w = canvasSize.width
                let h = canvasSize.height
                let cx = w * 0.5
                let poolY = h * 0.80

                let isDark = colorScheme == .dark
                let rimColor =
                    isDark
                    ? Color(red: 0.58, green: 0.26, blue: 0.04)
                    : Color(red: 0.44, green: 0.19, blue: 0.02)
                let midAmber =
                    isDark
                    ? Color(red: 0.96, green: 0.66, blue: 0.20)
                    : Color(red: 0.88, green: 0.54, blue: 0.12)
                let brightGold = Color(red: 1.0, green: 0.88, blue: 0.48)
                let specWhite = Color(red: 1.0, green: 0.98, blue: 0.91)

                // Expanding ripple ring on impact (phase in [0.62, 1.0])
                let rippleAge = phase >= 0.62 ? (phase - 0.62) / 0.38 : -1.0
                if rippleAge >= 0 {
                    let rx = w * (0.14 + 0.32 * CGFloat(rippleAge))
                    let ry = h * (0.045 + 0.08 * CGFloat(rippleAge))
                    let rippleAlpha = (1.0 - rippleAge) * (isDark ? 0.92 : 0.82)
                    let rect = CGRect(x: cx - rx, y: poolY - ry, width: rx * 2, height: ry * 2)
                    ctx.stroke(
                        Path(ellipseIn: rect),
                        with: .color(brightGold.opacity(rippleAlpha)),
                        lineWidth: max(1.1, w * 0.065)
                    )
                }

                // Subtle resting golden wine pool meniscus
                let baseRect = CGRect(
                    x: cx - w * 0.30, y: poolY - h * 0.06, width: w * 0.60, height: h * 0.12
                )
                ctx.fill(
                    Path(ellipseIn: baseRect),
                    with: .color(midAmber.opacity(isDark ? 0.45 : 0.34))
                )

                // Falling sculpted wine teardrop (phase in [0.0, 0.68])
                if phase < 0.68 {
                    let u = CGFloat(phase / 0.68)
                    let grow = min(1.0, u / 0.24)
                    let fallU = max(0.0, (u - 0.16) / 0.84)
                    let bulbY = h * (0.20 + (0.78 - 0.20) * fallU * fallU)
                    let r = w * (0.13 + 0.08 * grow) * (1.0 - 0.15 * max(0, (u - 0.85) / 0.15))
                    let tipY = bulbY - r * (1.7 + 0.65 * fallU)

                    var drop = Path()
                    drop.move(to: CGPoint(x: cx, y: tipY))
                    drop.addCurve(
                        to: CGPoint(x: cx + r, y: bulbY),
                        control1: CGPoint(x: cx + r * 0.18, y: tipY + (bulbY - tipY) * 0.42),
                        control2: CGPoint(x: cx + r, y: bulbY - r * 0.55)
                    )
                    drop.addArc(
                        center: CGPoint(x: cx, y: bulbY),
                        radius: r,
                        startAngle: .degrees(0),
                        endAngle: .degrees(180),
                        clockwise: false
                    )
                    drop.addCurve(
                        to: CGPoint(x: cx, y: tipY),
                        control1: CGPoint(x: cx - r, y: bulbY - r * 0.55),
                        control2: CGPoint(x: cx - r * 0.18, y: tipY + (bulbY - tipY) * 0.42)
                    )
                    drop.closeSubpath()

                    let alpha = min(1.0, Double(u / 0.12)) * (1.0 - max(0.0, Double((u - 0.88) / 0.12)))
                    let fillGradient = Gradient(colors: [midAmber, brightGold])
                    ctx.fill(
                        drop,
                        with: .linearGradient(
                            fillGradient,
                            startPoint: CGPoint(x: cx, y: tipY),
                            endPoint: CGPoint(x: cx, y: bulbY + r)
                        )
                    )
                    ctx.stroke(
                        drop,
                        with: .color(rimColor.opacity(0.92 * alpha)),
                        lineWidth: max(0.9, w * 0.048)
                    )

                    // Crisp specular highlight crescent
                    let specRect = CGRect(
                        x: cx - r * 0.50,
                        y: bulbY - r * 0.42,
                        width: r * 0.34,
                        height: r * 0.56
                    )
                    ctx.fill(
                        Path(ellipseIn: specRect),
                        with: .color(specWhite.opacity(0.94 * alpha))
                    )
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct WinePourUniforms {
    var size: SIMD2<Float>
    var time: Float
    var progress: Float
    var darkMode: Float
    var mode: Float
}

@MainActor
private enum WinePourMetalResources {
    static let device: MTLDevice? = MTLCreateSystemDefaultDevice()
    static let commandQueue: MTLCommandQueue? = device?.makeCommandQueue()
    static let pipelineState: MTLRenderPipelineState? = {
        guard let device else {
            Logger.wineKit.error("WinePourMetalResources: no default Metal device")
            return nil
        }
        guard let url = Bundle.main.url(forResource: "WinePourShader", withExtension: "metal") else {
            Logger.wineKit.error("WinePourMetalResources: WinePourShader.metal not found in bundle")
            return nil
        }
        do {
            let source = try String(contentsOf: url, encoding: .utf8)
            let library = try device.makeLibrary(source: source, options: nil)
            guard
                let vertexFn = library.makeFunction(name: "winePourVertex"),
                let fragmentFn = library.makeFunction(name: "winePourFragment")
            else {
                Logger.wineKit.error("WinePourMetalResources: missing shader entry points")
                return nil
            }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFn
            desc.fragmentFunction = fragmentFn
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            return try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            Logger.wineKit.error("WinePourMetalResources: shader compile failed: \(error.localizedDescription)")
            return nil
        }
    }()
}

private struct WinePourMetalView: NSViewRepresentable {
    let startDate: Date
    let fromProgress: Double
    let toProgress: Double
    let isIndeterminate: Bool
    let progressChangedAt: Date
    let darkMode: Bool
    let mode: WinePourMode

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
        coordinator.isIndeterminate = isIndeterminate
        coordinator.progressChangedAt = progressChangedAt
        coordinator.darkMode = darkMode
        coordinator.mode = mode
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        var startDate: Date = .now
        var fromProgress: Double = 0
        var toProgress: Double = 0
        var isIndeterminate: Bool = false
        var progressChangedAt: Date = .now
        var darkMode: Bool = false
        var mode: WinePourMode = .cardBackground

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
            let currentProgress: Float
            if isIndeterminate {
                currentProgress = -1.0
            } else {
                let t = min(1.0, max(0.0, now.timeIntervalSince(progressChangedAt) / 0.45))
                let eased = 1.0 - pow(1.0 - t, 3.0)
                currentProgress = Float(fromProgress + (toProgress - fromProgress) * eased)
            }
            let size = view.drawableSize

            var uniforms = WinePourUniforms(
                size: SIMD2<Float>(Float(size.width), Float(size.height)),
                time: elapsed,
                progress: currentProgress,
                darkMode: darkMode ? 1.0 : 0.0,
                mode: mode.rawValue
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
