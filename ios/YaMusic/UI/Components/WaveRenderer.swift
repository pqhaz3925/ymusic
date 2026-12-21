import Metal
import QuartzCore
import SwiftUI

#if canImport(UIKit)
import UIKit
typealias WavePlatformView = UIView
#else
import AppKit
typealias WavePlatformView = NSView
#endif

// MARK: - Inputs

/// Everything the renderer needs from SwiftUI. Pushed only when a value changes.
struct WaveConfig: Equatable {
    var isPlaying = false
    /// Exactly 4 sRGB colors.
    var palette: [SIMD3<Float>] = []
    var active = true
    var motion: WaveMotion = .full
    var reduceMotion = false
    /// Global coordinates, `nil` = no finger.
    var touch: CGPoint?
    var dim: Float = 1
    /// Shift both the wave and its falloff by this fraction of the drawable height.
    var verticalOffset: Float = 0
    var layeredFolds = false
}

// MARK: - Shared GPU objects

/// Device, queue and pipeline, created once. `nil` when Metal isn't available.
final class WaveMetal {
    static let shared = WaveMetal()

    let device: any MTLDevice
    let queue: any MTLCommandQueue
    let pipeline: any MTLRenderPipelineState

    #if os(macOS)
    lazy var printPipeline = (try? device.makeDefaultLibrary(bundle: .main)).flatMap {
        WavePrint.pipeline(device: device, library: $0)
    }
    #endif

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeDefaultLibrary(bundle: .main),
              let vertex = library.makeFunction(name: "waveVertex"),
              let fragment = library.makeFunction(name: "waveFragment") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vertex
        d.fragmentFunction = fragment
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: d) else { return nil }
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
    }
}

// MARK: - View

/// Hosts the CAMetalLayer and paces rendering. The motion itself is `WaveSmoother`
/// (WaveDynamics.swift); this view only decides when a frame is worth drawing.
///
/// Cost model, and why it is built this way:
/// - The drawable is one pixel per point (capped at 512 px wide on the phone, 1600 px on a Mac)
///   instead of native 3× Retina, keeping fragment cost low while keeping sheet edges crisp;
///   Core Animation upscales it.
/// - Frames come from a `CADisplayLink`: 60 Hz while music plays (20 Hz idle on phone, 30 Hz on
///   Mac; half that in eco mode / Low Power Mode). A warm Mac trades resolution for cadence.
/// - The link only exists while the view is visible, the app is active and motion is allowed.
///   Otherwise a single still frame is drawn and nothing runs at all. When playback stops the
///   picture is given a moment to come to rest first, so it never freezes mid-beat.
final class WaveLayerView: WavePlatformView {
    var spectrum: SpectrumSource? {
        didSet { if spectrum !== oldValue { stopWatching(oldValue); refresh() } }
    }

    var config = WaveConfig() {
        didSet {
            guard config != oldValue else { return }
            applyTouch()
            if config.palette != oldValue.palette || config.dim != oldValue.dim
                || config.verticalOffset != oldValue.verticalOffset || config.isPlaying != oldValue.isPlaying {
                needsStill = true
            }
            refresh()
        }
    }

    private var link: CADisplayLink?
    private var smoother = WaveSmoother()
    private var lastTimestamp: CFTimeInterval = 0
    private var appActive = true
    private var needsStill = true
    private var watching = false
    nonisolated(unsafe) private var observers: [any NSObjectProtocol] = []

    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    #if os(macOS)
    private var artwork: WavePrint?

    // Called by a URL-keyed SwiftUI task. Let the old ink clear while the next
    // image loads, so a cache hit never puts two faces on top of one another.
    // `false` when the image could not be loaded and the wave is left without a cover.
    func updateArtwork(_ url: URL?) async -> Bool {
        guard !Task.isCancelled else { return true }
        guard let url, let metal = WaveMetal.shared, let pipeline = metal.printPipeline else {
            clearArtwork()
            return true
        }
        let wait = artwork?.fadeOut() ?? 0
        async let pixels = WavePrint.load(url)
        if wait > 0, targetFPS > 0 {
            try? await Task.sleep(for: .seconds(wait))
        }
        guard !Task.isCancelled else { return true }
        clearArtwork()
        let data = await pixels
        guard !Task.isCancelled else { return true }
        guard let data else { return false }
        artwork = WavePrint(device: metal.device, queue: metal.queue, pipeline: pipeline, pixels: data, fadeIn: targetFPS > 0)
        needsStill = true
        refresh()
        return artwork != nil
    }

    private func clearArtwork() {
        guard artwork != nil else { return }
        artwork = nil
        needsStill = true
        refresh()
    }

    // Keep both drawables attached during the handoff. Only the motion travels between them.
    func inheritMotion(from source: WaveLayerView) {
        smoother = source.smoother
        needsStill = true
    }

    private(set) var transition: WaveTransition?

    func beginTransition(_ transition: WaveTransition) {
        self.transition = transition
        refresh()
    }
    #endif

    // MARK: Setup

    #if canImport(UIKit)
    override class var layerClass: AnyClass { CAMetalLayer.self }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .black
        setUp()
    }
    #else
    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        setUp()
    }

    override func makeBackingLayer() -> CALayer { CAMetalLayer() }
    #endif

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func setUp() {
        guard let metal = WaveMetal.shared, let l = metalLayer else { return }
        l.device = metal.device
        l.pixelFormat = .bgra8Unorm
        l.framebufferOnly = true
        l.isOpaque = true
        #if canImport(UIKit)
        l.maximumDrawableCount = 2
        #else
        // Leave a drawable available while the compositor still holds the previous frame
        // during a window transition or a late refresh.
        l.maximumDrawableCount = 3
        #endif
        l.contentsGravity = .resize
        l.magnificationFilter = .linear
        l.backgroundColor = CGColor(gray: 0, alpha: 1)

        let nc = NotificationCenter.default
        func on(_ name: Notification.Name, _ body: @escaping @MainActor (WaveLayerView) -> Void) {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { body(self) } }
            })
        }
        #if canImport(UIKit)
        appActive = UIApplication.shared.applicationState != .background
        on(UIApplication.didBecomeActiveNotification) { $0.appActive = true; $0.needsStill = true; $0.refresh() }
        // Stop at "will resign" already: no GPU work may be in flight once we're in the background.
        on(UIApplication.willResignActiveNotification) { $0.appActive = false; $0.refresh() }
        #else
        on(NSApplication.didBecomeActiveNotification) { $0.appActive = true; $0.needsStill = true; $0.refresh() }
        on(NSApplication.didHideNotification) { $0.appActive = false; $0.refresh() }
        on(NSApplication.didUnhideNotification) { $0.appActive = true; $0.refresh() }
        #endif
        on(ProcessInfo.thermalStateDidChangeNotification) {
            #if os(macOS)
            $0.resizeDrawable()
            #endif
            $0.refresh()
        }
        on(.NSProcessInfoPowerStateDidChange) { $0.refresh() }
    }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    // MARK: Lifecycle

    #if canImport(UIKit)
    override func didMoveToWindow() {
        super.didMoveToWindow()
        needsStill = true
        refresh()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        resizeDrawable()
    }
    #else
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsStill = true
        refresh()
    }

    override func layout() {
        super.layout()
        resizeDrawable()
    }

    // A hosted NSView isn't necessarily laid out when SwiftUI resizes it.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        resizeDrawable()
    }
    #endif

    private func resizeDrawable() {
        guard let l = metalLayer, bounds.width > 1, bounds.height > 1 else { return }
        // Clamped so tiny and huge views both stay sane.
        #if canImport(UIKit)
        let w = min(max(bounds.width, 64), 512)
        #else
        let limit: CGFloat = ProcessInfo.processInfo.thermalState == .fair ? 1280 : 1600
        let w = min(max(bounds.width, 64), limit)
        #endif
        let size = CGSize(width: w.rounded(), height: max(1, (w * bounds.height / bounds.width).rounded()))
        if l.drawableSize != size {
            l.drawableSize = size
            needsStill = true
            refresh()
        }
    }

    // MARK: Pacing

    private var visible: Bool {
        window != nil && appActive && config.active && bounds.width > 1 && bounds.height > 1
    }

    private var throttled: Bool {
        #if canImport(UIKit)
        if ProcessInfo.processInfo.thermalState == .fair { return true }
        #endif
        return config.motion == .eco || ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    /// On screen, and neither the user nor the device objects to motion.
    private var mayAnimate: Bool {
        guard visible, !config.reduceMotion else { return false }
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical: return false
        default: return true
        }
    }

    /// 0 = don't animate.
    private var targetFPS: Float {
        guard mayAnimate, config.motion != .still else { return 0 }
        #if canImport(UIKit)
        let fps: Float = config.isPlaying ? 60 : 20
        #else
        let fps: Float = config.isPlaying ? 60 : 30
        #endif
        return throttled ? fps / 2 : fps
    }

    /// The animation was just switched off (pause, static mode) while the picture is still
    /// in motion: keep drawing until it has come to rest.
    private var settling: Bool { link != nil && mayAnimate && !smoother.isAtRest }

    /// Re-evaluate whether to run the display link, after any input changed.
    private func refresh() {
        let fps = targetFPS
        if fps > 0 {
            startLink(fps: fps)
            startWatching()
        } else if settling {
            startLink(fps: 30)
            stopWatching(spectrum)
        } else {
            stopLink()
            stopWatching(spectrum)
            if visible, needsStill { drawStill() }
            #if os(macOS)
            if visible, transition != nil { startLink(fps: 60) }
            #endif
        }
    }

    private func startLink(fps: Float) {
        if link == nil {
            #if canImport(UIKit)
            let l = CADisplayLink(target: WeakLinkTarget(self), selector: #selector(WeakLinkTarget.tick(_:)))
            #else
            let l = displayLink(target: WeakLinkTarget(self), selector: #selector(WeakLinkTarget.tick(_:)))
            #endif
            l.add(to: .main, forMode: .common)
            link = l
            lastTimestamp = 0
        }
        #if canImport(UIKit)
        let minimum = min(fps, 10)
        #else
        let minimum = fps
        #endif
        link?.preferredFrameRateRange = CAFrameRateRange(minimum: minimum, maximum: fps, preferred: fps)
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    private func startWatching() {
        guard !watching, let spectrum else { return }
        spectrum.beginWatching()
        watching = true
    }

    private func stopWatching(_ source: SpectrumSource?) {
        guard watching else { return }
        source?.endWatching()
        watching = false
    }

    // MARK: Frames

    fileprivate func tick(_ link: CADisplayLink) {
        let animating = targetFPS > 0
        #if os(macOS)
        // The camera can move over a paused or static wave without advancing the simulation.
        if !animating, visible, transition != nil {
            draw()
            if transition == nil { stopLink() }
            return
        }
        #endif
        guard animating || settling else { refresh(); return }
        let now = link.targetTimestamp
        let dt = lastTimestamp > 0 ? now - lastTimestamp : 1.0 / 60
        lastTimestamp = now
        let playing = animating && config.isPlaying
        // This frame is presented at `now`: sample the exact media time sounding then
        // (Bluetooth/AirPods trim is handled inside `PlayheadClock`).
        let lead = min(max(now - CACurrentMediaTime(), 0), 0.05)
        smoother.step(dt: dt,
                      frame: playing ? (spectrum?.snapshot(lead: lead) ?? .zero) : .zero,
                      isPlaying: playing,
                      palette: config.palette)
        draw()
    }

    private func drawStill() {
        needsStill = false
        smoother.snap(palette: config.palette, isPlaying: config.isPlaying)
        draw()
    }

    private func applyTouch() {
        if let p = config.touch {
            #if canImport(UIKit)
            smoother.touchPoint = convert(p, from: nil)
            #else
            smoother.touchPoint = p
            #endif
            smoother.touchTarget = 1
        } else {
            smoother.touchTarget = 0
        }
    }

    private func draw() {
        guard let metal = WaveMetal.shared, let l = metalLayer,
              l.drawableSize.width >= 1, l.drawableSize.height >= 1,
              smoother.colors.count == 4,
              let drawable = l.nextDrawable(),
              let buffer = metal.queue.makeCommandBuffer() else { return }

        let size = l.drawableSize
        let sx = Float(size.width / max(bounds.width, 1)), sy = Float(size.height / max(bounds.height, 1))
        var u = smoother.uniforms
        u.view = SIMD4(Float(size.width), Float(size.height),
                       Float(smoother.touchPoint.x) * sx, Float(smoother.touchPoint.y) * sy)
        u.misc.x = config.dim
        u.framing.x = config.verticalOffset
        #if os(macOS)
        if transition != nil {
            // Window creation and drawable allocation must not eat the beginning of the move.
            let time = CACurrentMediaTime()
            if transition?.start == nil { transition?.start = time }
            transition?.apply(to: &u, at: time)
            // Hold the collapsed frame until AppKit finishes closing the window.
            if u.framing.z == 0, transition?.to == 1 { transition = nil }
        }
        // Match the home shader at the collapsed endpoint, including interrupted exits.
        u.framing.w = config.layeredFolds ? 1 - u.framing.z : 0
        #endif

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        #if os(macOS)
        if let artwork {
            artwork.bind(encoder, bounds: bounds.size, size: size, reveal: u.framing.w, animated: targetFPS > 0)
        } else {
            encoder.setRenderPipelineState(metal.pipeline)
        }
        #else
        encoder.setRenderPipelineState(metal.pipeline)
        #endif
        encoder.setFragmentBytes(&u, length: MemoryLayout<WaveUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }
}

/// `CADisplayLink` retains its target; this keeps the view free to go away.
private final class WeakLinkTarget: NSObject {
    weak var view: WaveLayerView?
    init(_ view: WaveLayerView) { self.view = view }

    @objc func tick(_ link: CADisplayLink) {
        guard let view else { link.invalidate(); return }
        view.tick(link)
    }
}

// MARK: - SwiftUI bridge

#if canImport(UIKit)
struct WaveLayerRepresentable: UIViewRepresentable {
    var config: WaveConfig
    var spectrum: SpectrumSource?

    func makeUIView(context: Context) -> WaveLayerView { WaveLayerView(frame: .zero) }

    func updateUIView(_ view: WaveLayerView, context: Context) {
        view.spectrum = spectrum
        view.config = config
    }
}
#else
struct WaveLayerRepresentable: NSViewRepresentable {
    var config: WaveConfig
    var spectrum: SpectrumSource?

    func makeNSView(context: Context) -> WaveLayerView { WaveLayerView(frame: .zero) }

    func updateNSView(_ view: WaveLayerView, context: Context) {
        view.spectrum = spectrum
        view.config = config
    }
}
#endif
