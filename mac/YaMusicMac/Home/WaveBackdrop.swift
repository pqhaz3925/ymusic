import SwiftUI

/// The home header and visualizer keep separate drawables and share the cover palette.
struct WaveBackdrop: View {
    var active: Bool
    var visualizerSurface: WaveLayerView?
    private var verticalOffset: Float { visualizerSurface == nil ? 0 : Float(WaveTransition.fullscreen.minY) }

    @Environment(Player.self) private var player
    @Environment(AppSettings.self) private var settings
    @Environment(WindowState.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if WaveMetal.shared != nil {
                WaveHost(surface: visualizerSurface ?? window.wave, config: config, spectrum: player.spectrumSource)
            } else {
                RadialGradient(colors: [palette[2], palette[0].opacity(0.7), .black],
                               center: UnitPoint(x: 0.5, y: 0.34 + CGFloat(verticalOffset)),
                               startRadius: 10, endRadius: 420)
            }
        }
        .task(id: active ? player.current?.id : nil) {
            guard active else { return }
            guard let url = player.current?.coverURL(200) else { window.palette = []; return }
            let colors = await CoverPalette.colors(for: url)
            if !Task.isCancelled { window.palette = colors ?? [] }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var palette: [Color] {
        let src = window.palette.isEmpty ? WaveBackground.defaultPalette : window.palette
        return (0..<4).map { src[$0 % src.count] }
    }

    private var config: WaveConfig {
        WaveConfig(isPlaying: player.isPlaying,
                   palette: palette.map { c in
                       let r = NSColor(c).usingColorSpace(.sRGB) ?? .black
                       return SIMD3(Float(r.redComponent), Float(r.greenComponent), Float(r.blueComponent))
                   },
                   active: active,
                   motion: player.isPlaying ? settings.waveMotion : .still,
                   reduceMotion: reduceMotion,
                   verticalOffset: verticalOffset, layeredFolds: visualizerSurface != nil)
    }
}

/// Keep the last frame in the inactive host until it is covered.
private struct WaveHost: NSViewRepresentable {
    let surface: WaveLayerView
    let config: WaveConfig
    let spectrum: SpectrumSource

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ host: NSView, context: Context) {
        if config.active, surface.superview !== host {
            surface.removeFromSuperview()
            surface.autoresizingMask = [.width, .height]
            surface.frame = host.bounds
            host.addSubview(surface)
        }
        guard surface.superview === host else { return }
        surface.spectrum = spectrum
        surface.config = config
    }

    static func dismantleNSView(_ host: NSView, coordinator: ()) {
        host.subviews.first?.removeFromSuperview()
    }
}
