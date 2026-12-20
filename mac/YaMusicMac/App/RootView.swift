import AppKit
import SwiftUI

enum SidebarItem: Hashable {
    case home, liked, history
    /// Playlist id: survives a refresh of the playlist list.
    case playlist(String)
}

/// Sidebar + detail stack, player bar at the bottom, search in the toolbar.
struct RootView: View {
    @Environment(AppModel.self) private var app
    @Environment(WindowState.self) private var windowState
    #if DEBUG
    @Environment(\.openSettings) private var openSettings
    #endif

    @State private var selection: SidebarItem? = .home
    @State private var path: [Destination] = []
    @State private var query = ""
    @State private var playlists: [Playlist] = []

    private var searchText: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    // Search temporarily replaces the sidebar selection. A click on the previous row
    // should leave search too, even though its underlying selection hasn't changed.
    private var sidebarSelection: Binding<SidebarItem?> {
        Binding(get: { searchText.isEmpty ? selection : nil }, set: { item in
            guard let item else { return }
            selection = item
            query = ""
            path = []
        })
    }

    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            Sidebar(selection: sidebarSelection, playlists: playlists)
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 320)
        } detail: {
            NavigationStack(path: $path) {
                detailRoot
                    .navigationDestination(for: Destination.self) { TrackListScreen(destination: $0) }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PlayerBar { artist in
                    if case .artist(let current) = path.last, current.id == artist.id { return }
                    path.append(.artist(Artist(id: artist.id, name: artist.name)))
                }
            }
        }
        .searchable(text: $query, placement: .toolbar, prompt: "Треки, альбомы, исполнители")
        .autocorrectionDisabled()
        .onChange(of: selection) { path = []; query = "" }
        .onChange(of: query) { path = [] }
        .sheet(isPresented: $app.showAuth) { SignInSheet() }
        .task(id: app.isSignedIn) { await loadPlaylists() }
        .background(WindowObserver { v in if windowState.visible != v { windowState.visible = v } })
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: DebugControl.show)) { note in
            let target = note.object as? String ?? ""
            switch target {
            case "home": selection = .home
            case "liked": selection = .liked
            case "history": selection = .history
            case "settings": openSettings()
            case _ where target.hasPrefix("search:"): query = String(target.dropFirst(7))
            case _ where target.hasPrefix("playlist:"): selection = .playlist(String(target.dropFirst(9)))
            case "first-playlist": if let p = playlists.first { selection = .playlist(p.id) }
            default: break
            }
        }
        #endif
    }

    @ViewBuilder
    private var detailRoot: some View {
        if !app.isSignedIn {
            SignedOutView()
        } else if !searchText.isEmpty {
            SearchScreen(query: searchText)
        } else {
            switch selection ?? .home {
            case .home: HomeScreen()
            case .liked: TrackListScreen(destination: .liked).id("liked")
            case .history: TrackListScreen(destination: .history).id("history")
            case .playlist(let id):
                if let p = playlists.first(where: { $0.id == id }) {
                    TrackListScreen(destination: .playlist(p)).id(id)
                } else {
                    ContentUnavailableView("Плейлист не найден", systemImage: "music.note.list")
                }
            }
        }
    }

    private func loadPlaylists() async {
        guard app.isSignedIn else { playlists = []; return }
        if let cached = app.library.cached(.playlists) { playlists = cached }
        if let fresh = try? await app.library.load(.playlists) { playlists = fresh }
    }
}

struct Sidebar: View {
    @Binding var selection: SidebarItem?
    let playlists: [Playlist]

    @Environment(AppModel.self) private var app
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        List(selection: $selection) {
            Section {
                shortcut(.home, "Главная", symbol: "house.fill", color: Theme.accent)
                shortcut(.liked, "Мне нравится", symbol: "heart.fill", color: .pink)
                shortcut(.history, "История", symbol: "clock.arrow.circlepath",
                         color: Color(red: 0.69, green: 0.64, blue: 1))
            }
            if !playlists.isEmpty {
                Section {
                    ForEach(playlists) { playlist in playlistRow(playlist) }
                } header: {
                    Text("Плейлисты")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.secondaryText)
                        .padding(.top, 6)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            if app.isSignedIn {
                settingsButton
            } else {
                Button("Войти в Яндекс Музыку") { app.showAuth = true }
                    .buttonStyle(AccentButtonStyle())
                    .padding(12)
            }
        }
    }

    private func shortcut(_ item: SidebarItem, _ title: String, symbol: String, color: Color) -> some View {
        let selected = selection == item
        let label = Text(title).font(.body.weight(selected ? .semibold : .medium)).lineLimit(1)
        return HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(selected ? .black : color)
                .frame(width: 32, height: 32)
                .glassEffect(.regular.tint(selected ? color : color.opacity(0.18)), in: .rect(cornerRadius: 9))
                .background(selected ? color : color.opacity(0.1), in: .rect(cornerRadius: 9))
                .accessibilityHidden(true)
            if item == .liked, !app.likedIds.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        label
                        Spacer(minLength: 6)
                        Text(app.likedIds.count.formatted())
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(Fmt.tracks(app.likedIds.count))
                    }
                    label
                }
            } else {
                label
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
        .tag(item)
    }

    private func playlistRow(_ playlist: Playlist) -> some View {
        HStack(spacing: 10) {
            CoverImage(url: playlist.coverURL(100), cornerRadius: 7)
                .frame(width: 32, height: 32)
                .background {
                    Image(systemName: "music.note.list")
                        .foregroundStyle(Theme.accent)
                        .accessibilityHidden(true)
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.title).font(.body.weight(.medium))
                if let detail = playlist.trackCount.map(Fmt.tracks) ?? playlist.ownerName, !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .help(playlist.title)
        .accessibilityElement(children: .combine)
        .tag(SidebarItem.playlist(playlist.id))
    }

    private var settingsButton: some View {
        Button { openSettings() } label: {
            HStack(spacing: 10) {
                Image(systemName: "gearshape").font(.title3).frame(width: 32)
                Text("Настройки").fontWeight(.medium)
                Spacer()
                Text("⌘,").foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .frame(height: 36)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .padding(10)
    }
}

struct SignedOutView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        ContentUnavailableView {
            Label("Войдите в Яндекс Музыку", systemImage: "music.note")
        } description: {
            Text("Нужен OAuth-токен Яндекса. Он хранится только в Связке ключей на этом Mac.")
        } actions: {
            Button("Войти…") { app.showAuth = true }
                .buttonStyle(AccentButtonStyle())
                .controlSize(.large)
        }
        .navigationTitle("Музыка")
    }
}

/// Reports whether the hosting window is visible (occlusion state), so animated content can
/// stop when the window is minimised or covered.
struct WindowObserver: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let v = ObserverView()
        v.onChange = onChange
        return v
    }

    func updateNSView(_ view: ObserverView, context: Context) { view.onChange = onChange }

    final class ObserverView: NSView {
        var onChange: ((Bool) -> Void)?
        private var token: (any NSObjectProtocol)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let token { NotificationCenter.default.removeObserver(token) }
            token = nil
            guard let window else { return }
            token = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.report() }
            }
            report()
        }

        private func report() {
            guard let window else { return }
            onChange?(window.occlusionState.contains(.visible))
        }
    }
}
