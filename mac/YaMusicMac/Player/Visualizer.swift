import AppKit
import SwiftUI

/// A display-sized window on the current Space. AppKit's native full-screen animation
/// snapshots the window, which would freeze the wave while the desktop slides away.
private final class VisualizerWindow: NSWindow {
    let wave = WaveLayerView(frame: .zero)
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    // Cover this display's menu bar for the lifetime of the visualizer, even
    // when the user is working on another display. Never move keyboard focus.
    func updateLevel(for screen: NSScreen) {
        level = NSScreen.screens.count > 1 && screen.visibleFrame != screen.frame
            ? .init(rawValue: NSWindow.Level.mainMenu.rawValue + 1) : .normal
    }

    // Borderless windows have no standard close button to perform the action.
    var onClose: (() -> Void)?
    override func performClose(_ sender: Any?) { onClose?() }
}

@Observable
final class WindowState: NSObject, NSWindowDelegate {
    static let centerCoverKey = "ym.visualizer.centerCover"
    static let autoHideControlsKey = "ym.visualizer.autoHideControls"

    var visible = true
    let wave = WaveLayerView(frame: .zero)
    var palette: [Color] = []
    private var visualizer: VisualizerWindow?
    private var previousPresentation: NSApplication.PresentationOptions?
    private(set) var visualizerVisible = false
    private(set) var expanded = false

    func toggleVisualizer(app: AppModel) {
        if visualizer != nil {
            closeVisualizer()
            return
        }

        guard let screen = NSApp.mainWindow?.screen ?? NSScreen.main else { return }
        let window = VisualizerWindow(contentRect: screen.frame, styleMask: [.borderless, .closable],
                                      backing: .buffered, defer: false)
        window.title = "Визуализатор"
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.animationBehavior = .none
        window.collectionBehavior = .fullScreenAuxiliary
        window.updateLevel(for: screen)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.delegate = self
        window.onClose = { [weak self] in self?.closeVisualizer() }
        window.wave.inheritMotion(from: wave)
        window.wave.layer?.isOpaque = false
        window.wave.layer?.backgroundColor = nil
        let view = Visualizer(surface: window.wave)
            .environment(app)
            .environment(app.player)
            .environment(app.settings)
            .environment(self)
            .preferredColorScheme(.dark)
        visualizer = window
        visualizerVisible = true
        window.contentView = NSHostingView(rootView: view)
        window.makeKeyAndOrderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        animate(window, opening: true)
    }

    var visualizerIsKey: Bool { visualizer?.isKeyWindow == true }

    func closeVisualizer() {
        guard let visualizer, expanded else { return }
        wave.inheritMotion(from: visualizer.wave)
        animate(visualizer, opening: false)
    }

    private func animate(_ window: VisualizerWindow, opening: Bool) {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let now = CACurrentMediaTime()
        let current = window.wave.transition
        let home = current?.home ?? homeFrame(in: window)
        let progress = current?.progress(at: now) ?? 1
        let matched = !reduce && home != nil && WaveMetal.shared != nil
        let duration = matched ? (opening ? 0.48 : 0.38 * max(0.25, progress)) : 0.18
        if matched, let home {
            window.wave.beginTransition(WaveTransition(home: home, start: opening ? nil : now, duration: duration,
                                                       from: opening ? 0 : progress, to: opening ? 1 : 0))
        }
        expanded = opening
        if opening && matched {
            window.alphaValue = 1
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            // Keep the wave opaque until it has almost reached its original position.
            context.timingFunction = matched ? CAMediaTimingFunction(controlPoints: 0.88, 0, 0.96, 0.06)
                                             : CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().alphaValue = opening ? 1 : 0
        } completionHandler: { [weak window] in
            guard !opening else { return }
            Task { @MainActor in window?.close() }
        }
    }

    private func homeFrame(in window: NSWindow) -> CGRect? {
        guard let home = wave.window, home.screen == window.screen, !wave.visibleRect.isEmpty,
              home.isVisible, !home.isMiniaturized, wave.bounds.width > 1, wave.bounds.height > 1 else { return nil }
        let rect = home.convertToScreen(wave.convert(wave.bounds, to: nil))
        let screen = window.frame
        guard screen.contains(CGPoint(x: rect.midX, y: rect.maxY - 0.35 * rect.height)) else { return nil }
        return CGRect(x: (rect.minX - screen.minX) / screen.width, y: (screen.maxY - rect.maxY) / screen.height,
                      width: rect.width / screen.width, height: rect.height / screen.height)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // Presentation options apply to the entire desktop. On a second display,
        // toggling them on key changes hides the primary Dock and can steal focus back.
        guard NSScreen.screens.count == 1 else { return }
        previousPresentation = NSApp.presentationOptions
        NSApp.presentationOptions = [.autoHideDock, .autoHideMenuBar]
    }

    func windowDidResignKey(_ notification: Notification) {
        restorePresentation()
    }

    private func restorePresentation() {
        if let previousPresentation { NSApp.presentationOptions = previousPresentation }
        previousPresentation = nil
        NSCursor.setHiddenUntilMouseMoves(false)
    }

    func windowDidChangeScreen(_ notification: Notification) {
        guard let visualizer, let screen = visualizer.screen else { return }
        visualizer.updateLevel(for: screen)
        if screen.frame != visualizer.frame { visualizer.setFrame(screen.frame, display: true) }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        visualizerVisible = visualizer?.occlusionState.contains(.visible) == true
    }

    func windowWillClose(_ notification: Notification) {
        restorePresentation()
        visualizerVisible = false
        expanded = false
        visualizer = nil
    }
}

private struct Visualizer: View {
    let surface: WaveLayerView
    @Environment(AppModel.self) private var app
    @Environment(Player.self) private var player
    @Environment(WindowState.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(WindowState.autoHideControlsKey) private var autoHide = false
    @AppStorage(WindowState.centerCoverKey) private var centerCover = false
    /// The central image did not load: show the small one with the title until it does.
    @State private var artworkMissing = false
    @State private var controlsShown = true
    @State private var hideTask: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .bottom) {
            WaveBackdrop(active: window.visualizerVisible, visualizerSurface: surface)
                .task(id: centeredArtwork) { [centeredArtwork] in await showArtwork(centeredArtwork) }
            if let url = centeredArtwork, WaveMetal.shared?.printPipeline == nil {
                GeometryReader { proxy in
                    let side = min(320, min(proxy.size.width, proxy.size.height) * 0.34)
                    CoverImage(url: url, cornerRadius: side * 0.065)
                        .id(url)
                        .frame(width: side, height: side)
                        .clipShape(.rect(cornerRadius: side * 0.065))
                        .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .opacity(window.expanded ? 1 : 0)
                .animation(reduceMotion ? nil : window.expanded
                           ? .easeOut(duration: 0.22).delay(0.2) : .easeIn(duration: 0.12),
                           value: window.expanded)
            }
            controls
                .opacity(controlsShown ? 1 : 0)
                .allowsHitTesting(controlsShown)
                .animation(reduceMotion ? nil : .easeInOut(duration: controlsShown ? 0.18 : 0.5),
                           value: controlsShown)
                .offset(y: window.expanded || reduceMotion ? 0 : 14)
                .opacity(window.expanded ? 1 : 0)
                .animation(reduceMotion ? nil : window.expanded
                           ? .easeOut(duration: 0.26).delay(0.16) : .easeIn(duration: 0.13),
                           value: window.expanded)
        }
        .ignoresSafeArea()
        .contentShape(.rect)
        .onContinuousHover { phase in
            if autoHide, case .active = phase { reveal() }
        }
        .onTapGesture { if autoHide { reveal() } }
        .onChange(of: autoHide) { reveal() }
        .onChange(of: player.isPlaying, initial: true) { reveal() }
        .onChange(of: player.current?.id) { reveal() }
        .onChange(of: window.visualizerVisible) { reveal() }
        .onDisappear { hideTask?.cancel() }
    }

    private func reveal() {
        hideTask?.cancel()
        controlsShown = true
        guard autoHide, player.isPlaying, window.visualizerVisible else {
            if window.visualizerIsKey { NSCursor.setHiddenUntilMouseMoves(false) }
            return
        }
        hideTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            controlsShown = false
            if window.visualizerIsKey { NSCursor.setHiddenUntilMouseMoves(true) }
        }
    }

    /// Runs until the image is in the wave or the track changes.
    private func showArtwork(_ url: URL?) async {
        artworkMissing = false
        var delay = 2.0
        while !Task.isCancelled {
            let shown = await surface.updateArtwork(url)
            guard !Task.isCancelled else { return }
            artworkMissing = !shown
            if shown { return }
            try? await Task.sleep(for: .seconds(delay))
            delay = min(delay * 2, 30)
        }
    }

    private var centeredArtwork: URL? {
        centerCover ? player.current?.coverURL(600) : nil
    }

    private var controls: some View {
        HStack(spacing: 36) {
            HStack(spacing: 14) {
                if let track = player.current {
                    if centeredArtwork == nil || artworkMissing {
                        CoverImage(url: track.coverURL(200), cornerRadius: 9)
                            .frame(width: 56, height: 56)
                            .clipShape(.rect(cornerRadius: 9))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(track.fullTitle).font(.system(size: 18, weight: .semibold))
                        Text(track.artistLine).font(.system(size: 15)).foregroundStyle(.white.opacity(0.72))
                    }
                    .lineLimit(1)
                    // Feather only the actual label bounds, not the entire left column.
                    .background {
                        RoundedRectangle(cornerRadius: 20)
                            .fill(.black.opacity(0.42))
                            .padding(-18)
                            .blur(radius: 16)
                            .allowsHitTesting(false)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if player.current != nil {
                transport
            } else if player.buffering {
                ProgressView()
            } else if app.isSignedIn {
                Button { player.playWave(HomeScreen.myWave.id) } label: {
                    Label("Моя волна", systemImage: "play.fill")
                }
            } else {
                Text("Войдите в плеер, чтобы включить музыку")
            }

            Button { window.closeVisualizer() } label: {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .frame(width: 44, height: 44)
            }
            .glassEffect(.regular.interactive(), in: .circle)
            .keyboardShortcut(.cancelAction)
            .help("Закрыть визуализатор (Esc)")
            .accessibilityLabel("Закрыть визуализатор")
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.system(size: 19, weight: .semibold))
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .foregroundStyle(.white)
        .padding(.horizontal, 48)
        .padding(.bottom, 44)
        .padding(.top, 120)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.72)], startPoint: .top, endPoint: .bottom))
    }

    private var transport: some View {
        HStack(spacing: 18) {
            Button { player.previous() } label: {
                Image(systemName: "backward.fill").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Предыдущий трек")
            Button { player.togglePlay() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 26, weight: .bold))
                    .frame(width: 60, height: 60)
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            .accessibilityLabel(player.isPlaying ? "Пауза" : "Воспроизвести")
            Button { player.next() } label: {
                Image(systemName: "forward.fill").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Следующий трек")
        }
    }
}
