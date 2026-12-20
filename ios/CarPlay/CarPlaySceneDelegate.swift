import CarPlay
import Observation

/// The phone and car drive the same queue, downloads and remote commands.
@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private let app = YaMusicApp.model
    private var player: Player { app.player }
    private weak var controller: CPInterfaceController?
    private var observation: Task<Void, Never>?
    private var collectionTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private weak var wave: CPListItem?
    private weak var search: CPListItem?
    private weak var trackList: CPListTemplate?
    private weak var upNext: CPListTemplate?
    private var queueSnapshot: [String] = []
    private var likeState: Bool?
    private var rows: [(id: String, item: CPListItem)] = []

    func templateApplicationScene(_ scene: CPTemplateApplicationScene,
                                  didConnect interfaceController: CPInterfaceController) {
        controller = interfaceController
        let now = CPNowPlayingTemplate.shared
        observation?.cancel()
        now.add(self)
        now.upNextTitle = "Очередь"
        showRoot()
        // Observe transport changes, never elapsed time or individual spectrum frames.
        let changes = Observations { [app] in
            let player = app.player
            return (app.accountGeneration, app.isOffline, player.current?.id, player.isPlaying,
                    player.buffering, player.waveStationId, player.index, player.queue.count,
                    player.current.map(app.isLiked) ?? false)
        }
        let initial = app.accountGeneration
        observation = Task { [weak self] in
            var account = initial
            for await state in changes {
                guard let self, !Task.isCancelled else { break }
                if account != state.0 {
                    account = state.0
                    showRoot()
                }
                refresh()
            }
        }
    }

    func templateApplicationScene(_ scene: CPTemplateApplicationScene,
                                  didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        observation?.cancel()
        collectionTask?.cancel()
        searchTask?.cancel()
        CPNowPlayingTemplate.shared.remove(self)
        CPNowPlayingTemplate.shared.updateNowPlayingButtons([])
        CPNowPlayingTemplate.shared.isUpNextButtonEnabled = false
        likeState = nil
        controller = nil
        rows = []
    }

    private func showRoot() {
        collectionTask?.cancel()
        searchTask?.cancel()
        trackList = nil
        upNext = nil
        rows = []
        let root = CPListTemplate(title: "Музыка", sections: [])
        root.showsSpinnerWhileEmpty = false
        root.emptyViewTitleVariants = ["Войдите в Музыку на iPhone"]
        if app.isSignedIn {
            let station = row("Моя волна", symbol: "waveform") { owner in
                if WaveTuning.isMyWave(owner.player.waveStationId) {
                    if !owner.player.isPlaying { owner.player.resume() }
                } else {
                    owner.player.playWave(owner.app.settings.waveTuning.stationId)
                }
                owner.showPlayer()
            }
            if let cover = UIImage(named: "MyWave.jpg") {
                let size = CPListItem.maximumImageSize
                let scale = controller?.carTraitCollection.displayScale ?? 2
                station.setImage(cover.preparingThumbnail(of: CGSize(width: size.width * scale,
                                                                      height: size.height * scale)))
            }
            station.playingIndicatorLocation = .trailing
            wave = station
            let find = row("Поиск", symbol: "magnifyingglass") { owner in
                let template = CPSearchTemplate()
                template.delegate = owner
                owner.push(template)
            }
            search = find
            let items = [station, collection("Мне нравится", "heart.fill", .liked),
                         collection("Скачанное", "arrow.down.circle.fill", .downloads),
                         collection("История", "clock", .history), find]
            root.updateSections([CPListSection(items: Array(items.prefix(CPListTemplate.maximumItemCount)))])
        }
        controller?.setRootTemplate(root, animated: false, completion: nil)
    }

    private func refresh() {
        let active = WaveTuning.isMyWave(player.waveStationId)
        wave?.isEnabled = !app.isOffline || active
        wave?.isPlaying = active && player.isPlaying && !player.buffering
        wave?.setDetailText(active ? player.current?.fullTitle : nil)
        search?.isEnabled = !app.isOffline
        let currentID = player.isPlaying && !player.buffering ? player.current?.id : nil
        for row in rows where row.item.isPlaying != (currentID == row.id) {
            row.item.isPlaying = currentID == row.id
        }
        let now = CPNowPlayingTemplate.shared
        now.isUpNextButtonEnabled = player.index + 1 < player.queue.count
        if let upNext { updateQueue(upNext) }
        guard app.isSignedIn, let track = player.current else {
            if likeState != nil { now.updateNowPlayingButtons([]) }
            likeState = nil
            return
        }
        let liked = app.isLiked(track)
        guard liked != likeState else { return }
        likeState = liked
        let icon = liked ? "heart.fill" : "heart"
        let like = CPNowPlayingImageButton(image: UIImage(systemName: icon)!) { [weak self] _ in
            guard let self, let current = player.current else { return }
            app.toggleLike(current)
        }
        now.updateNowPlayingButtons([like])
    }

    private func push(_ template: CPTemplate) {
        guard let controller, controller.topTemplate !== template else { return }
        if controller.templates.contains(where: { $0 === template }) {
            controller.pop(to: template, animated: true, completion: nil)
        } else {
            controller.pushTemplate(template, animated: true, completion: nil)
        }
    }

    private func showPlayer() { push(CPNowPlayingTemplate.shared) }

    private func row(_ title: String, detail: String? = nil, symbol: String? = nil,
                     action: @escaping (CarPlaySceneDelegate) -> Void) -> CPListItem {
        let item = CPListItem(text: title, detailText: detail, image: symbol.flatMap { UIImage(systemName: $0) })
        let account = app.accountGeneration
        item.handler = { [weak self] _, done in
            defer { done() }
            guard let self, controller != nil, app.isSignedIn, account == app.accountGeneration else { return }
            action(self)
        }
        return item
    }

    private func collection(_ title: String, _ symbol: String, _ destination: Destination) -> CPListItem {
        let item = row(title, symbol: symbol) { $0.open(title, destination) }
        item.accessoryType = .disclosureIndicator
        return item
    }

    private func open(_ title: String, _ destination: Destination) {
        collectionTask?.cancel()
        let list = CPListTemplate(title: title, sections: [])
        trackList = list
        rows = []
        list.showsSpinnerWhileEmpty = true
        push(list)
        collectionTask = Task { [weak self, weak list, app] in
            let tracks: [Track]
            do {
                if app.isOffline {
                    tracks = (app.cachedTracks(of: destination) ?? []).filter { app.store.hasLocalCopy($0.id) }
                } else {
                    tracks = try await app.tracks(of: destination)
                }
            } catch {
                guard !Task.isCancelled else { return }
                list?.emptyViewTitleVariants = ["Не удалось загрузить треки"]
                list?.showsSpinnerWhileEmpty = false
                return
            }
            guard let self, let list, !Task.isCancelled, list === trackList else { return }
            list.emptyViewTitleVariants = [app.isOffline ? "Нет скачанных треков" : "Здесь пока нет треков"]
            list.showsSpinnerWhileEmpty = false
            let items = tracks.prefix(min(50, CPListTemplate.maximumItemCount)).enumerated().map { index, track in
                let item = row(track.fullTitle, detail: track.artistLine) { owner in
                    CollectionPlayback.play(tracks, startAt: index, player: owner.player,
                                            store: app.store, offline: app.isOffline)
                    owner.showPlayer()
                }
                item.isExplicitContent = track.explicit
                item.isPlaying = player.isPlaying && !player.buffering && player.current?.id == track.id
                rows.append((track.id, item))
                return item
            }
            if !items.isEmpty { list.updateSections([CPListSection(items: items)]) }
        }
    }
}

extension CarPlaySceneDelegate: @preconcurrency CPNowPlayingTemplateObserver {
    func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        let list = CPListTemplate(title: "Далее", sections: [])
        upNext = list
        queueSnapshot = []
        updateQueue(list)
        push(list)
    }

    private func updateQueue(_ list: CPListTemplate) {
        list.showsSpinnerWhileEmpty = false
        list.emptyViewTitleVariants = ["Очередь пуста"]
        let indices = player.queue.indices.dropFirst(player.index + 1).prefix(min(25, CPListTemplate.maximumItemCount))
        let snapshot = indices.map { "\($0):\(player.queue[$0].id)" }
        guard snapshot != queueSnapshot else { return }
        queueSnapshot = snapshot
        let items = indices.map { index in
            let track = player.queue[index]
            return row(track.fullTitle, detail: track.artistLine) { owner in
                guard owner.player.queue.indices.contains(index), owner.player.queue[index].id == track.id else { return }
                owner.player.select(index: index)
                owner.showPlayer()
            }
        }
        list.updateSections(items.isEmpty ? [] : [CPListSection(items: items)])
    }
}

extension CarPlaySceneDelegate: CPSearchTemplateDelegate {
    func searchTemplate(_ searchTemplate: CPSearchTemplate, updatedSearchText searchText: String,
                        completionHandler: @escaping ([CPListItem]) -> Void) {
        searchTask?.cancel()
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !app.isOffline, app.isSignedIn else { completionHandler([]); return }
        searchTask = Task { [weak self, app] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled,
                  let hits = try? await app.service.search(query, scope: .all, page: 0).results,
                  !Task.isCancelled, self != nil else { completionHandler([]); return }
            let items = hits.artists.prefix(2).map(ShelfItem.artist) + hits.tracks.prefix(10).map(ShelfItem.track)
            let ordered = [hits.best].compactMap { $0 } + items.filter { $0.id != hits.best?.id }
            completionHandler(ordered.prefix(CPListTemplate.maximumItemCount).map { hit in
                let row: CPListItem
                switch hit {
                case .artist(let a): row = CPListItem(text: a.name, detailText: "Исполнитель")
                case .track(let t): row = CPListItem(text: t.fullTitle, detailText: t.artistLine)
                case .album(let a): row = CPListItem(text: a.title, detailText: "Альбом")
                case .playlist(let p): row = CPListItem(text: p.title, detailText: "Плейлист")
                }
                row.userInfo = hit
                return row
            })
        }
    }

    func searchTemplate(_ searchTemplate: CPSearchTemplate, selectedResult item: CPListItem,
                        completionHandler: @escaping () -> Void) {
        defer { completionHandler() }
        guard controller?.topTemplate === searchTemplate, let hit = item.userInfo as? ShelfItem, app.isSignedIn else { return }
        switch hit {
        case .artist(let artist): open(artist.name, .artist(artist))
        case .album(let album): open(album.title, .album(album))
        case .playlist(let playlist): open(playlist.title, .playlist(playlist))
        case .track(let track):
            player.play([track])
            showPlayer()
        }
    }
}
