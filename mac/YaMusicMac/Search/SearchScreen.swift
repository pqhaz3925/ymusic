import SwiftUI

/// The best match determines which section leads the toolbar search results.
struct SearchScreen: View {
    let query: String

    @Environment(AppModel.self) private var app
    @State private var results: SearchResults?
    @State private var failure: String?

    var body: some View {
        Group {
            if let results {
                if isEmpty(results) {
                    ContentUnavailableView.search(text: query)
                } else {
                    content(results)
                }
            } else if let failure {
                ContentUnavailableView("Поиск не удался", systemImage: "exclamationmark.magnifyingglass",
                                       description: Text(failure))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Поиск")
        .task { await search() }
    }

    private func content(_ r: SearchResults) -> some View {
        let bestTrack: Track? = if case .track(let t) = r.best { t } else { nil }
        let tracks = Array(Self.bestFirst(r.tracks, bestTrack).prefix(12))
        return ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                // The API's best match decides what leads: an artist / album / playlist shelf
                // goes above the tracks (with the match first in it), a track tops the list.
                if let lead = Self.leadingShelf(r) { shelf(lead, r) }
                if !tracks.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Треки").font(.title2.bold()).padding(.horizontal, Layout.gutter)
                        VStack(spacing: 0) {
                            ForEach(Array(tracks.enumerated()), id: \.offset) { i, t in
                                CompactTrackRow(track: t, index: i, all: tracks)
                            }
                        }
                        .padding(.horizontal, Layout.gutter - 8)
                    }
                }
                ForEach(ShelfKind.allCases.filter { $0 != Self.leadingShelf(r) }, id: \.self) { shelf($0, r) }
            }
            .padding(.vertical, 20)
        }
    }

    private enum ShelfKind: CaseIterable { case artists, albums, playlists }

    @ViewBuilder
    private func shelf(_ kind: ShelfKind, _ r: SearchResults) -> some View {
        let (title, found): (String, [ShelfItem]) = switch kind {
        case .artists: ("Исполнители", r.artists.map(ShelfItem.artist))
        case .albums: ("Альбомы", r.albums.map(ShelfItem.album))
        case .playlists: ("Плейлисты", r.playlists.map(ShelfItem.playlist))
        }
        let best = r.best.flatMap { Self.kind(of: $0) == kind ? $0 : nil }
        let items = Self.bestFirst(found, best)
        if !items.isEmpty { CoverShelf(title: title, items: items) }
    }

    private static func kind(of item: ShelfItem) -> ShelfKind? {
        switch item {
        case .artist: .artists
        case .album: .albums
        case .playlist: .playlists
        case .track: nil
        }
    }

    private static func leadingShelf(_ r: SearchResults) -> ShelfKind? { r.best.flatMap(kind(of:)) }

    /// `list` with `best` moved (or added) to the front.
    private static func bestFirst<T: Identifiable>(_ list: [T], _ best: T?) -> [T] {
        guard let best, list.first?.id != best.id else { return list }
        return [best] + list.filter { $0.id != best.id }
    }

    private func isEmpty(_ r: SearchResults) -> Bool {
        r.best == nil && r.tracks.isEmpty && r.albums.isEmpty && r.artists.isEmpty && r.playlists.isEmpty
    }

    private func search() async {
        // The parent keys this screen by query. Keep the results when navigating back.
        guard results == nil else { return }
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        failure = nil
        // Debounce typing.
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }
        do {
            let r = try await app.service.search(q)
            guard !Task.isCancelled else { return }
            results = r
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            failure = error.localizedDescription
        }
    }
}

/// One track line for short lists: click plays, hover shows a play glyph.
struct CompactTrackRow: View {
    let track: Track
    let index: Int
    let all: [Track]

    @Environment(Player.self) private var player
    @Environment(AppModel.self) private var app
    @State private var hover = false

    var body: some View {
        let current = player.current?.id == track.id
        Button { player.play(all, startAt: index) } label: {
            HStack(spacing: 12) {
                CoverImage(url: track.coverURL(100), cornerRadius: 5)
                    .frame(width: 38, height: 38)
                    .overlay {
                        if hover || current {
                            Image(systemName: current && player.isPlaying ? "speaker.wave.2.fill" : "play.fill")
                                .foregroundStyle(current ? Theme.accent : .white)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(.black.opacity(0.45), in: .rect(cornerRadius: 5))
                        }
                    }
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.fullTitle)
                        .fontWeight(current ? .semibold : .regular)
                        .foregroundStyle(current ? Theme.accent : .primary)
                        .lineLimit(1)
                    Text(track.artistLine).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                if app.isLiked(track) {
                    Image(systemName: "heart.fill").foregroundStyle(Theme.accent).font(.caption)
                }
                Text(Fmt.duration(ms: track.durationMs))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(hover ? Color.white.opacity(0.07) : .clear, in: .rect(cornerRadius: 8))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .contextMenu { TrackMenuItems(app: app, tracks: [track], playFrom: index, all: all) }
    }
}
