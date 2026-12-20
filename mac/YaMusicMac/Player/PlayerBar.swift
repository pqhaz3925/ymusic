import SwiftUI

/// Glass player bar pinned to the bottom of the detail column.
/// Only `Scrubber` reads `player.elapsed`; everything else changes on track / state changes.
struct PlayerBar: View {
    @Environment(Player.self) private var player
    let openArtist: (ArtistRef) -> Void

    var body: some View {
        if player.current != nil || player.waveStationId != nil {
            HStack(spacing: 18) {
                TrackInfo(openArtist: openArtist)
                    .frame(minWidth: 180, idealWidth: 260, maxWidth: 300, alignment: .leading)
                VStack(spacing: 2) {
                    Transport()
                    Scrubber()
                }
                .frame(maxWidth: 560)
                StreamInfo()
                    .frame(minWidth: 125, idealWidth: 145, maxWidth: 185, alignment: .trailing)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .rect(cornerRadius: 22))
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
            .padding(.top, 4)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

private struct TrackInfo: View {
    @Environment(Player.self) private var player
    @Environment(AppModel.self) private var app
    let openArtist: (ArtistRef) -> Void

    var body: some View {
        HStack(spacing: 10) {
            CoverImage(url: player.current?.coverURL(200), cornerRadius: 7)
                .frame(width: 46, height: 46)
            VStack(alignment: .leading, spacing: 2) {
                Text(player.current?.fullTitle ?? "Подбираем музыку…")
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                ArtistLine(track: player.current, openArtist: openArtist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let t = player.current {
                let liked = app.isLiked(t)
                Button { app.toggleLike(t) } label: {
                    Image(systemName: liked ? "heart.fill" : "heart")
                        .foregroundStyle(liked ? Theme.accent : .secondary)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.borderless)
                .help(liked ? "Убрать из «Мне нравится»" : "Мне нравится")
            }
        }
    }
}

private struct ArtistLine: View {
    let track: Track?
    let openArtist: (ArtistRef) -> Void
    @State private var hovered: ArtistRef?
    @State private var hoveringMenu = false

    var body: some View {
        if let track, let first = track.artists.first {
            if track.artists.count == 1 {
                name(first)
            } else {
                credits(track)
            }
        } else {
            Text(" ")
        }
    }

    private func credits(_ track: Track) -> some View {
        let artists = Array(track.artists.enumerated())
        let names = track.artistLine
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                ForEach(artists, id: \.offset) { index, artist in
                    if index > 0 { Text(", ") }
                    name(artist)
                }
            }
            // In a narrow bar, truncate the whole line and offer every artist in one menu.
            Menu {
                ForEach(artists, id: \.offset) { _, artist in
                    Button(artist.name) { openArtist(artist) }
                        .disabled(artist.id.isEmpty)
                }
            } label: {
                Text(names).underline(hoveringMenu)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .onHover { hoveringMenu = $0 }
            .help(names)
            .accessibilityLabel("Исполнители: \(names)")
        }
    }

    @ViewBuilder
    private func name(_ artist: ArtistRef) -> some View {
        if artist.id.isEmpty {
            Text(artist.name)
        } else {
            Button { openArtist(artist) } label: {
                Text(artist.name).underline(hovered == artist)
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 ? artist : nil }
            .help("Открыть страницу исполнителя \(artist.name)")
        }
    }
}

private struct Transport: View {
    @Environment(Player.self) private var player

    var body: some View {
        HStack(spacing: 22) {
            Button { cycleRepeat() } label: {
                Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                    .foregroundStyle(player.repeatMode == .off ? Color.secondary : Theme.accent)
            }
            .help(repeatHelp)
            .disabled(player.waveStationId != nil)

            Button { player.previous() } label: { Image(systemName: "backward.fill") }
                .help("Предыдущий трек")
            Button { player.togglePlay() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 22))
                    .frame(width: 26)
                    .contentTransition(.symbolEffect(.replace))
            }
            .help(player.isPlaying ? "Пауза" : "Воспроизвести")
            Button { player.next() } label: { Image(systemName: "forward.fill") }
                .help("Следующий трек")

            Button { player.dislikeCurrent() } label: { Image(systemName: "hand.thumbsdown") }
                .foregroundStyle(.secondary)
                .help("Не нравится")
                .opacity(player.waveStationId != nil ? 1 : 0)
                .disabled(player.waveStationId == nil)
        }
        .font(.system(size: 15))
        .buttonStyle(.borderless)
        .foregroundStyle(.primary)
    }

    private var repeatHelp: String {
        switch player.repeatMode {
        case .off: "Повтор выключен"
        case .all: "Повтор всех"
        case .one: "Повтор трека"
        }
    }

    private func cycleRepeat() {
        player.repeatMode = switch player.repeatMode {
        case .off: .all
        case .all: .one
        case .one: .off
        }
    }
}

/// The only view that follows the playhead (~2 updates a second while playing).
private struct Scrubber: View {
    @Environment(Player.self) private var player
    @State private var dragging: Double?

    var body: some View {
        let duration = max(player.duration, 1)
        let shown = min(dragging ?? player.elapsed, duration)
        HStack(spacing: 8) {
            Text(Fmt.time(shown))
                .frame(width: 44, alignment: .trailing)
            Slider(value: Binding(get: { shown }, set: { dragging = $0 }),
                   in: 0...duration) { editing in
                if !editing, let v = dragging {
                    player.seek(to: v)
                    dragging = nil
                }
            }
            .controlSize(.mini)
            .disabled(player.current == nil || player.duration <= 0)
            Text(Fmt.time(player.duration))
                .frame(width: 44, alignment: .leading)
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
    }
}

/// Quality badge, buffering, notices.
private struct StreamInfo: View {
    @Environment(AppModel.self) private var app
    @Environment(WindowState.self) private var window
    @Environment(Player.self) private var player
    @State private var inspecting = false

    var body: some View {
        HStack(spacing: 8) {
            if player.buffering {
                ProgressView().controlSize(.small)
                    .help("Загрузка…")
            }
            if let notice = player.notice {
                Image(systemName: "wifi.exclamationmark")
                    .foregroundStyle(.orange)
                    .help(notice)
            }
            if let quality = player.currentQuality {
                let flac = player.audioFormat?.codec == "FLAC"
                Button { inspecting.toggle() } label: {
                    Text(player.audioFormat?.badge ?? (quality == .lossless ? "…" : quality.badge))
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .foregroundStyle(flac ? Theme.accent : .secondary)
                        .overlay(Capsule().strokeBorder(flac ? Theme.accent.opacity(0.7) : Color.secondary.opacity(0.5)))
                }
                .buttonStyle(.plain)
                .help(detail(quality) + " · Нажмите для анализа звука")
                .popover(isPresented: $inspecting, arrowEdge: .bottom) {
                    AudioInspectionView().environment(player)
                }
            }
            Button { window.toggleVisualizer(app: app) } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .help("Открыть визуализатор (⌘T)")
            .accessibilityLabel("Открыть визуализатор")
            .disabled(player.current == nil)
        }
    }

    private func detail(_ q: AudioQuality) -> String {
        var parts = [q.title]
        if !player.currentCodec.isEmpty { parts.append(player.currentCodec) }
        if let kbps = player.currentBitrateKbps { parts.append("\(kbps) кбит/с") }
        if player.isLocalPlayback { parts.append("из кэша") }
        return parts.joined(separator: " · ")
    }
}
