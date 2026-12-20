import SwiftUI

/// "Поиск" tab: debounced search with best result, tracks, albums, artists, playlists.
/// With an empty field: recent queries and what was listened to lately.
struct SearchView: View {
    @Environment(AppModel.self) private var app
    @Environment(Player.self) private var player
    @Environment(TrackStore.self) private var store

    @State private var query = ""
    @State private var successfulQuery: String?
    @State private var recents: [String] = RecentQueries.load()
    /// Listening history, newest first, one entry per track.
    @State private var history: [Track] = []
    @State private var historyLoadedAt: Date?

    private let columns = [GridItem(.adaptive(minimum: 110, maximum: 160), spacing: 12)]
    /// Rows of the "Недавно слушали" list; the whole history is the play queue.
    private static let recentShown = 8

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Group {
            if !trimmedQuery.isEmpty && !app.isOffline {
                CatalogResults(query: trimmedQuery, onSuccess: { successfulQuery = $0 }) { results, scope in
                    VStack(alignment: .leading, spacing: 22) {
                        resultContent(results, scope: scope)
                    }
                    .padding(.horizontal, Theme.gutter)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        if app.isOffline { offlineState }
                        if trimmedQuery.isEmpty {
                            if !app.isOffline { recentQueriesSection }
                            recentlyPlayedSection
                            if !app.isOffline && recents.isEmpty && history.isEmpty {
                                EmptyStateView(icon: "magnifyingglass", title: "Что послушаем?",
                                               subtitle: "Найдите треки, альбомы и исполнителей.")
                            }
                        }
                    }
                    .padding(.horizontal, Theme.gutter)
                    .padding(.top, 4)
                    .padding(.bottom, 24)
                }
                .scrollIndicators(.hidden)
                .scrollDismissesKeyboard(.immediately)
            }
        }
        .navigationTitle("Поиск")
        .navigationDestination(for: Destination.self) { DestinationView(destination: $0) }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "Треки, альбомы, исполнители")
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .onChange(of: trimmedQuery) {
            successfulQuery = nil
            if trimmedQuery.isEmpty { Task { await loadHistory() } }
        }
        .onChange(of: app.isSignedIn) {
            history = []
            historyLoadedAt = nil
            successfulQuery = nil
        }
        .onSubmit(of: .search) { remember(query) }
        .task { await loadHistory() }
        // Leaving for an album / artist / playlist (or another tab) after a search counts as
        // using it: most searches end with a tap on a result, not with the keyboard's Search.
        .onDisappear { if successfulQuery == trimmedQuery { remember(query) } }
    }

    // MARK: Sections

    private var offlineState: some View {
        VStack(spacing: 4) {
            EmptyStateView(icon: "wifi.slash", title: "Поиск недоступен офлайн",
                           subtitle: app.network.isOnline
                               ? "Включён режим «Только скачанное». Выключите его в настройках, чтобы искать."
                               : "Нет подключения к интернету. Скачанные треки можно слушать в Коллекции.")
            NavigationLink(value: Destination.downloads) {
                Label("Открыть скачанное", systemImage: "arrow.down.circle")
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.glass)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var recentQueriesSection: some View {
        if !recents.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Недавние запросы").font(.title3.weight(.bold))
                    Spacer()
                    Button("Очистить") { clearRecents() }
                        .font(.subheadline)
                        .foregroundStyle(Theme.accent)
                }
                FlowChips(items: recents) { q in
                    query = q
                    remember(q)
                } onRemove: { q in
                    recents.removeAll { $0 == q }
                    RecentQueries.save(recents)
                }
            }
        }
    }

    @ViewBuilder
    private var recentlyPlayedSection: some View {
        if !history.isEmpty {
            let queue = history
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Недавно слушали").font(.title3.weight(.bold))
                    Spacer()
                    NavigationLink(value: Destination.history) {
                        Text("Вся история").font(.subheadline)
                    }
                    .foregroundStyle(Theme.accent)
                }
                LazyVStack(spacing: 0) {
                    ForEach(Array(queue.prefix(Self.recentShown).enumerated()), id: \.element.id) { i, t in
                        TrackRow(track: t) {
                            CollectionPlayback.play(queue, startAt: i, player: player, store: store,
                                                    offline: app.isOffline)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func resultContent(_ r: SearchResults, scope: SearchScope) -> some View {
        // The separate best card only appears in the overview.
        let best = scope == .all ? r.best : nil
        let tracks = scope == .all
            ? Array(r.tracks.filter { ShelfItem.track($0).id != best?.id }.prefix(20))
            : r.tracks
        let artists = r.artists.filter { ShelfItem.artist($0).id != best?.id }
        let albums = r.albums.filter { ShelfItem.album($0).id != best?.id }
        let playlists = r.playlists.filter { ShelfItem.playlist($0).id != best?.id }

        if let best {
            BestResultCard(item: best) { t in
                remember(query)
                player.play([t] + tracks)
            }
        }

        if !tracks.isEmpty {
            if scope == .all { sectionTitle("Треки") }
            LazyVStack(spacing: 0) {
                ForEach(Array(tracks.enumerated()), id: \.element.id) { i, t in
                    TrackRow(track: t) {
                        remember(query)
                        player.play(tracks, startAt: i)
                    }
                }
            }
        }
        if !artists.isEmpty {
            if scope == .all { sectionTitle("Исполнители") }
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                ForEach(artists) { a in
                    NavigationLink(value: Destination.artist(a)) {
                        ShelfCard(title: a.name, subtitle: "Исполнитель",
                                  url: a.coverURL(400), circular: true)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        if !albums.isEmpty {
            if scope == .all { sectionTitle("Альбомы") }
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                ForEach(albums) { a in
                    NavigationLink(value: Destination.album(a)) {
                        ShelfCard(title: a.title, subtitle: albumSubtitle(a),
                                  url: a.coverURL(400), circular: false)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        if !playlists.isEmpty {
            if scope == .all { sectionTitle("Плейлисты") }
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                ForEach(playlists) { p in
                    NavigationLink(value: Destination.playlist(p)) {
                        ShelfCard(title: p.title, subtitle: p.ownerName,
                                  url: p.coverURL(400), circular: false)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func sectionTitle(_ s: String) -> some View {
        Text(s).font(.title3.weight(.bold)).padding(.top, 4)
    }

    /// "Artist · 2024".
    private func albumSubtitle(_ a: Album) -> String {
        [a.artists.map(\.name).joined(separator: ", "), a.year.map(String.init) ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private func remember(_ raw: String) {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        recents.removeAll { $0.caseInsensitiveCompare(q) == .orderedSame }
        recents.insert(q, at: 0)
        if recents.count > 12 { recents.removeLast(recents.count - 12) }
        RecentQueries.save(recents)
    }

    private func clearRecents() {
        withAnimation { recents = [] }
        RecentQueries.save([])
    }

    // MARK: Recently played

    /// Cached history at once, then a fresh copy (at most every 30 s: the tab reappears a lot).
    private func loadHistory() async {
        if history.isEmpty, let cached = app.cachedTracks(of: .history) {
            history = Self.recent(cached, nowPlaying: player.current)
        } else if let now = player.current, history.first?.id != now.id {
            history = Self.recent(history, nowPlaying: now)
        }
        guard app.network.isOnline, !app.settings.offlineMode else { return }
        if let at = historyLoadedAt, Date.now.timeIntervalSince(at) < 30 { return }
        guard let fresh = try? await app.tracks(of: .history), !Task.isCancelled else { return }
        historyLoadedAt = .now
        withAnimation(.easeOut(duration: 0.2)) {
            history = Self.recent(fresh, nowPlaying: player.current)
        }
    }

    /// The track playing now first (the server's history lags behind), then the history,
    /// each track once.
    private static func recent(_ list: [Track], nowPlaying: Track?) -> [Track] {
        var seen = Set<String>()
        return ([nowPlaying].compactMap { $0 } + list).filter { seen.insert($0.id).inserted }
    }
}

/// Big card for the top "best" result.
private struct BestResultCard: View {
    let item: ShelfItem
    /// Plays a best-match track (the caller queues the other found tracks after it).
    let play: (Track) -> Void

    var body: some View {
        Group {
            switch item {
            case .track(let t):
                Button { play(t) } label: {
                    card(title: t.fullTitle, subtitle: t.artistLine, url: t.coverURL(600), kind: "Трек")
                }
                .buttonStyle(.plain)
            case .album(let a):
                NavigationLink(value: Destination.album(a)) {
                    card(title: a.title, subtitle: a.artists.map(\.name).joined(separator: ", "),
                         url: a.coverURL(600), kind: "Альбом")
                }
                .buttonStyle(.plain)
            case .artist(let a):
                NavigationLink(value: Destination.artist(a)) {
                    card(title: a.name, subtitle: nil, url: a.coverURL(600), kind: "Исполнитель", circular: true)
                }
                .buttonStyle(.plain)
            case .playlist(let p):
                NavigationLink(value: Destination.playlist(p)) {
                    card(title: p.title, subtitle: p.ownerName, url: p.coverURL(600), kind: "Плейлист")
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func card(title: String, subtitle: String?, url: URL?, kind: String,
                      circular: Bool = false) -> some View {
        HStack(spacing: 14) {
            Group {
                if circular && url == nil {
                    ArtistMonogram(name: title)
                } else {
                    CoverImage(url: url, cornerRadius: circular ? 42 : 10)
                }
            }
            .frame(width: 84, height: 84)
            VStack(alignment: .leading, spacing: 4) {
                Text("Лучший результат · \(kind)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                Text(title).font(.headline).lineLimit(2)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if case .track = item {
                Image(systemName: "play.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .padding(.trailing, 8)
            } else {
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.secondaryText)
                    .padding(.trailing, 8)
            }
        }
        .padding(10)
        .contentShape(.rect)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }
}

private struct ShelfCard: View {
    let title: String
    let subtitle: String?
    let url: URL?
    let circular: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if circular && url == nil {
                    ArtistMonogram(name: title)
                } else {
                    CoverImage(url: url, cornerRadius: circular ? 999 : Theme.cornerRadius)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle).font(.caption).foregroundStyle(Theme.secondaryText).lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Simple wrapping chip row for recent queries.
private struct FlowChips: View {
    let items: [String]
    let onTap: (String) -> Void
    let onRemove: (String) -> Void

    var body: some View {
        FlowLayout(spacing: 8) {
            ForEach(items, id: \.self) { q in
                HStack(spacing: 4) {
                    Button { onTap(q) } label: {
                        Text(q).font(.subheadline)
                    }
                    .buttonStyle(.plain)
                    Button { onRemove(q) } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Удалить запрос \(q)")
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
        }
    }
}

private struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > maxW && x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
        }
        return CGSize(width: maxW.isFinite ? maxW : x, height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > bounds.maxX && x > bounds.minX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
        }
    }
}

enum RecentQueries {
    private static let key = "recentSearchQueries"

    static func load() -> [String] {
        UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    static func save(_ q: [String]) {
        UserDefaults.standard.set(q, forKey: key)
    }
}
