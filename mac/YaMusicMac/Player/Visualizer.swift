import AppKit
import SwiftUI

/// Keep the browsing window and its navigation stack intact while AppKit presents the wave.
@Observable
final class WindowState: NSObject, NSWindowDelegate {
    static let autoHideControlsKey = "ym.visualizer.autoHideControls"

    var visible = true
    let wave = WaveLayerView(frame: .zero)
    var palette: [Color] = []
    private var visualizer: NSWindow?
    var visualizerVisible = false

    func toggleVisualizer(app: AppModel) {
        if visualizer != nil {
            closeVisualizer()
            return
        }

        let screen = NSApp.mainWindow?.screen ?? NSScreen.main
        let view = Visualizer()
            .environment(app)
            .environment(app.player)
            .environment(app.settings)
            .environment(self)
            .preferredColorScheme(.dark)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 560),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false, screen: screen)
        window.title = "Визуализатор"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.collectionBehavior = .fullScreenPrimary
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: view)
        window.center()
        visualizer = window
        window.makeKeyAndOrderFront(nil)
        visualizerVisible = window.occlusionState.contains(.visible)
        window.toggleFullScreen(nil)
    }

    var visualizerIsKey: Bool { visualizer?.isKeyWindow == true }

    func closeVisualizer() { visualizer?.close() }

    func windowDidExitFullScreen(_ notification: Notification) {
        closeVisualizer()
    }

    func windowWillClose(_ notification: Notification) {
        NSCursor.setHiddenUntilMouseMoves(false)
        visualizerVisible = false
        visualizer = nil
    }
}

private struct Visualizer: View {
    @Environment(AppModel.self) private var app
    @Environment(Player.self) private var player
    @Environment(WindowState.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(WindowState.autoHideControlsKey) private var autoHide = false
    @State private var controlsShown = true
    @State private var hideTask: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black
            WaveBackdrop(active: window.visualizerVisible, verticalOffset: 0.15)
            controls
                .opacity(controlsShown ? 1 : 0)
                .allowsHitTesting(controlsShown)
                .animation(reduceMotion ? nil : .easeInOut(duration: controlsShown ? 0.18 : 0.5),
                           value: controlsShown)
        }
        .ignoresSafeArea()
        .contentShape(.rect)
        .onContinuousHover { phase in
            if autoHide, case .active = phase { reveal() }
        }
        .onTapGesture { if autoHide { reveal() } }
        .onExitCommand { window.closeVisualizer() }
        .background(WindowObserver { window.visualizerVisible = $0 })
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

    private var controls: some View {
        HStack(spacing: 36) {
            HStack(spacing: 14) {
                if let track = player.current {
                    CoverImage(url: track.coverURL(200), cornerRadius: 9)
                        .frame(width: 56, height: 56)
                        .clipShape(.rect(cornerRadius: 9))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(track.fullTitle).font(.system(size: 18, weight: .semibold))
                        Text(track.artistLine).font(.system(size: 15)).foregroundStyle(.white.opacity(0.72))
                    }
                    .lineLimit(1)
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
                    .background(.white.opacity(0.14), in: .circle)
            }
            .accessibilityLabel(player.isPlaying ? "Пауза" : "Воспроизвести")
            Button { player.next() } label: {
                Image(systemName: "forward.fill").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Следующий трек")
        }
    }
}
