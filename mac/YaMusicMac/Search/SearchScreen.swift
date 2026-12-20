import SwiftUI

struct SearchScreen: View {
    let query: String

    var body: some View {
        CatalogResults(query: query) { results, scope in
            VStack(alignment: .leading, spacing: 26) {
                if scope == .all {
                    overview(results)
                } else if scope == .track {
                    trackRows(results.tracks)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: Layout.card), spacing: 16)],
                              alignment: .leading, spacing: 20) {
                        ForEach(results.artists) { artist in
                            NavigationLink(value: Destination.artist(artist)) { ShelfCard(item: .artist(artist)) }
                        }
                        ForEach(results.albums) { album in
                            NavigationLink(value: Destination.album(album)) { ShelfCard(item: .album(album)) }
                        }
                        ForEach(results.playlists) { playlist in
                            NavigationLink(value: Destination.playlist(playlist)) { ShelfCard(item: .playlist(playlist)) }
                        }
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, Layout.gutter)
                }
            }
        }
        .navigationTitle("Поиск")
    }

    @ViewBuilder
    private func overview(_ r: SearchResults) -> some View {
        // The core includes the best item at the head of its category.
        let artists = r.artists.map(ShelfItem.artist).filter { $0.id != r.best?.id }
        let albums = r.albums.map(ShelfItem.album)
        let playlists = r.playlists.map(ShelfItem.playlist)
        if case .artist(let artist) = r.best {
            NavigationLink(value: Destination.artist(artist)) {
                HStack(spacing: 18) {
                    CoverImage(url: artist.coverURL(400), cornerRadius: 44)
                        .frame(width: 88, height: 88)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Исполнитель").font(.callout.weight(.medium)).foregroundStyle(Theme.accent)
                        Text(artist.name).font(.largeTitle.bold()).lineLimit(2)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.secondary).padding(.trailing, 10)
                }
                .padding(14)
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22))
                .background {
                    GeometryReader { bounds in
                        CoverImage(url: artist.coverURL(400))
                            .frame(width: bounds.size.width, height: bounds.size.height)
                            .blur(radius: 40)
                            .opacity(0.48)
                            .clipShape(.rect(cornerRadius: 22))
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, Layout.gutter)
        }
        if case .album = r.best { CoverShelf(title: "Альбомы", items: albums) }
        if case .playlist = r.best { CoverShelf(title: "Плейлисты", items: playlists) }
        if !r.tracks.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Треки").font(.title2.bold()).padding(.horizontal, Layout.gutter)
                trackRows(Array(r.tracks.prefix(12)))
            }
        }
        if !artists.isEmpty { CoverShelf(title: "Исполнители", items: artists) }
        if !albums.isEmpty, albums.first?.id != r.best?.id { CoverShelf(title: "Альбомы", items: albums) }
        if !playlists.isEmpty, playlists.first?.id != r.best?.id { CoverShelf(title: "Плейлисты", items: playlists) }
    }

    private func trackRows(_ tracks: [Track]) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(tracks.enumerated()), id: \.element.id) { i, t in
                CompactTrackRow(track: t, index: i, all: tracks)
            }
        }
        .padding(.horizontal, Layout.gutter - 8)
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
