import Foundation
import Observation

enum AppTab: Hashable { case home, collection, search }

/// App-wide state and wiring: service, player, settings, network, storage, library cache.
@Observable
final class AppModel {
    var tab: AppTab = .home
    var showNowPlaying = false
    var showAuth = false
    var showSettings = false
    /// Ids of liked tracks (for hearts). Loaded from cache at start, refreshed from the API.
    private(set) var likedIds: Set<String> = []

    private(set) var service: any MusicService
    let settings: AppSettings
    let network: NetworkMonitor
    let quality: QualityController
    let store: TrackStore
    let library: Library
    let player: Player

    /// Every callback and in-flight request belongs to exactly one login, even after A → B → A.
    @ObservationIgnored private var accountGeneration = 0

    /// Likes made while offline, flushed when the network is back. id -> desired state.
    @ObservationIgnored private var pendingLikes: [String: Bool] = [:]
    @ObservationIgnored private var flushingLikes = false
    /// Dislikes made while offline, flushed when the network is back. id -> desired state.
    @ObservationIgnored private var pendingDislikes: [String: Bool] = [:]
    @ObservationIgnored private var flushingDislikes = false
    /// Listens made offline or during app exit, flushed to `/play-audio` when online.
    @ObservationIgnored private var pendingPlays: [PlayReport] = []
    @ObservationIgnored private var flushingPlays = false
    @ObservationIgnored private var networkWatch: Task<Void, Never>?
    private static let pendingKey = "ym.pending-likes"
    private static let pendingDislikesKey = "ym.pending-dislikes"
    private static let pendingPlaysKey = "ym.pending-plays"
    private static let maxPendingPlays = 500

    init() {
        #if DEBUG
        // Dev sign-in without the OAuth sheet: `-ymToken <token>` as a launch argument
        // (launch arguments land in the UserDefaults argument domain).
        let debugToken = UserDefaults.standard.string(forKey: "ymToken")
        PerfProbe.startIfRequested()
        #endif
        let token = TokenStore.load()
        let service: any MusicService = Self.makeService(token: token)
        isSignedIn = token != nil
        let settings = AppSettings()
        let network = NetworkMonitor()
        let quality = QualityController(settings: settings, network: network)
        let store = TrackStore(service: service, settings: settings, network: network, quality: quality)
        self.service = service
        self.settings = settings
        self.network = network
        self.quality = quality
        self.store = store
        self.library = Library(service: service)
        self.player = Player(service: service, store: store, quality: quality, network: network, settings: settings)
        #if os(macOS)
        store.cacheUpgradesEnabled = isSignedIn
        #endif
        #if DEBUG
        if let debugToken, debugToken.count >= 20, debugToken != token {
            replaceAccount(token: debugToken)
        }
        #endif
        if isSignedIn {
            pendingLikes = (UserDefaults.standard.dictionary(forKey: Self.pendingKey) as? [String: Bool]) ?? [:]
            pendingDislikes = (UserDefaults.standard.dictionary(forKey: Self.pendingDislikesKey) as? [String: Bool]) ?? [:]
            if let data = UserDefaults.standard.data(forKey: Self.pendingPlaysKey),
               let decoded = try? JSONDecoder().decode([PlayReport].self, from: data) {
                pendingPlays = decoded
            }
        }
        if let ids = library.cached(.likedIds) { likedIds = Set(ids) }
        applyPendingLocally()
        bindPlayer()
        watchNetwork()
        syncAccount()
        #if DEBUG
        PerfProbe.status = { [player, quality, network, store] in
            "playing=\(player.isPlaying ? 1 : 0) buf=\(player.buffering ? 1 : 0) t=\(Int(player.elapsed)) "
                + "q=\(player.currentQuality?.rawValue ?? "-") local=\(player.isLocalPlayback ? 1 : 0) "
                + "want=\(quality.effective.rawValue) net=\(network.link.rawValue) "
                + "kbps=\(Int(quality.throughputKbps ?? 0)) dl=\(store.downloaded.count) "
                + "track=\(player.current?.id ?? "-") notice=\(player.notice ?? "-")"
        }
        // Dev launch arguments for repeatable on-device checks (see scripts/perf-ios.sh):
        //   -autoplay                      start My Wave
        //   -ymPlay wave|liked|downloads   start that source
        //   -ymOffline YES|NO              set the "downloaded only" switch (persists!)
        //   -ymQuality lq|nq|hq|lossless   set the Wi-Fi streaming quality (persists!)
        let d = UserDefaults.standard
        if d.object(forKey: "ymOffline") != nil { settings.offlineMode = d.bool(forKey: "ymOffline") }
        if let q = d.string(forKey: "ymQuality").flatMap(AudioQuality.init(rawValue:)) { settings.streamQualityWiFi = q }
        //   -ymThrottleKbps N [-ymThrottleSeconds S]   simulate a weak link for audio fetches
        //   -ymSkipEvery S                 press "next" every S seconds
        if d.double(forKey: "ymThrottleKbps") > 0 {
            let secs = d.double(forKey: "ymThrottleSeconds")
            FetchEngine.debugThrottle = (d.double(forKey: "ymThrottleKbps") * 1000 / 8,
                                         secs > 0 ? FetchEngine.now + secs : 0)
        }
        if d.double(forKey: "ymSkipEvery") > 0 {
            let every = d.double(forKey: "ymSkipEvery")
            Task { @MainActor [player] in
                while true {
                    try? await Task.sleep(for: .seconds(every))
                    player.next()
                }
            }
        }
        let source = d.string(forKey: "ymPlay")
            ?? (ProcessInfo.processInfo.arguments.contains("-autoplay") ? "wave" : nil)
        if let source {
            Task { @MainActor [self] in
                try? await Task.sleep(for: .seconds(1))
                switch source {
                case "downloads": player.play(store.downloaded)
                case "liked": player.play((try? await library.load(.liked)) ?? [])
                default: player.playWave("user:onyourwave")
                }
            }
        }
        #endif
    }

    /// Stored (not a Keychain read) so views update when it changes.
    private(set) var isSignedIn = false

    /// Playback may only use what's on disk: no route, or the user asked for it.
    var isOffline: Bool { !network.isOnline || settings.offlineMode }

    private func bindPlayer() {
        let generation = accountGeneration
        player.onReportPlay = { [weak self] report, persistFirst in
            guard let self, generation == self.accountGeneration else { return }
            self.reportPlay(report, persistFirst: persistFirst)
        }
        player.onLike = { [weak self] track in
            guard let self, generation == self.accountGeneration, !self.isLiked(track) else { return }
            self.toggleLike(track)
        }
        player.onDislike = { [weak self] track in
            guard let self, generation == self.accountGeneration else { return }
            self.dislike(track)
        }
    }

    private func syncAccount(refresh: Bool = true) {
        let generation = accountGeneration
        Task {
            guard generation == accountGeneration else { return }
            if refresh { await refreshLikes() } else { await flushPendingLikes() }
            guard generation == accountGeneration else { return }
            await flushPendingDislikes()
            guard generation == accountGeneration else { return }
            await flushPendingPlays()
        }
    }

    func signIn(token: String) {
        if isSignedIn, TokenStore.load() == token { return }
        replaceAccount(token: token)
        syncAccount()
    }

    func signOut() {
        replaceAccount(token: nil)
    }

    /// The persisted queue belongs to the current Keychain entry. Invalidate it before
    /// replacing that entry, including direct token changes and a debug launch override.
    private func replaceAccount(token: String?) {
        accountGeneration += 1
        #if os(macOS)
        store.cacheUpgradesEnabled = false
        #endif
        player.resetForAccountChange()
        flushingLikes = false
        flushingDislikes = false
        flushingPlays = false
        library.wipe()
        likedIds = []
        pendingLikes = [:]
        pendingDislikes = [:]
        pendingPlays = []
        UserDefaults.standard.removeObject(forKey: Self.pendingKey)
        UserDefaults.standard.removeObject(forKey: Self.pendingDislikesKey)
        UserDefaults.standard.removeObject(forKey: Self.pendingPlaysKey)

        if let token { TokenStore.save(token) } else { TokenStore.clear() }
        isSignedIn = token != nil
        service = Self.makeService(token: token)
        player.service = service
        store.service = service
        #if os(macOS)
        store.cacheUpgradesEnabled = isSignedIn
        #endif
        library.service = service
        bindPlayer()
    }

    // MARK: Likes

    func isLiked(_ track: Track) -> Bool { likedIds.contains(track.id) }

    func toggleLike(_ track: Track) {
        let on = !likedIds.contains(track.id)
        if on { likedIds.insert(track.id) } else { likedIds.remove(track.id) }
        // Keep the cached "liked" list in step so the collection is right even offline.
        if var list = library.cached(.liked) {
            list.removeAll { $0.id == track.id }
            if on { list.insert(track, at: 0) }
            library.store(list, for: .liked)
        }
        if on, settings.autoDownloadLiked { store.download([track]) }
        player.notifyLikeChanged(track, liked: on)
        let svc = service
        let generation = accountGeneration
        Task {
            guard generation == accountGeneration else { return }
            do {
                try await svc.setLiked(on, track: track)
            } catch where error.isNetworkFailure {
                guard generation == accountGeneration else { return }
                pendingLikes[track.id] = on
                savePending()
            } catch {}
        }
    }

    /// Persist a track dislike to the user's account (queued offline if unreachable).
    func dislike(_ track: Track) {
        guard isSignedIn else { return }
        if likedIds.remove(track.id) != nil {
            if var list = library.cached(.liked) {
                list.removeAll { $0.id == track.id }
                library.store(list, for: .liked)
            }
            if pendingLikes.removeValue(forKey: track.id) != nil { savePending() }
        }
        let svc = service
        let generation = accountGeneration
        Task {
            guard generation == accountGeneration else { return }
            do {
                try await svc.setDisliked(true, track: track)
            } catch where error.isNetworkFailure {
                guard generation == accountGeneration else { return }
                pendingDislikes[track.id] = true
                savePendingDislikes()
            } catch {
                #if DEBUG
                print("setDisliked(\(track.id)) failed: \(error)")
                #endif
            }
        }
    }

    /// One queue for checkpoints and final reports. Always merge before scheduling the
    /// sender so an older checkpoint cannot be sent after a newer final for the same play.
    func reportPlay(_ report: PlayReport, persistFirst _: Bool) {
        guard isSignedIn else { return }
        upsertPendingPlay(report)
        guard network.isOnline else { return }
        let generation = accountGeneration
        Task {
            guard generation == accountGeneration else { return }
            await flushPendingPlays()
        }
    }

    /// Pull liked ids (cheap) and replay likes that were made offline.
    func refreshLikes() async {
        let generation = accountGeneration
        await flushPendingLikes()
        guard generation == accountGeneration else { return }
        if let ids = try? await library.load(.likedIds), generation == accountGeneration {
            likedIds = Set(ids)
            applyPendingLocally()
        }
    }

    private func flushPendingLikes() async {
        guard !flushingLikes, !pendingLikes.isEmpty, network.isOnline, isSignedIn else { return }
        let generation = accountGeneration
        flushingLikes = true
        defer { if generation == accountGeneration { flushingLikes = false } }
        let svc = service
        for (id, on) in pendingLikes {
            do {
                try await svc.setLiked(on, track: Track(id: id, title: ""))
            } catch where error.isNetworkFailure {
                guard generation == accountGeneration else { return }
                break
            } catch {} // Reject permanent errors.
            guard generation == accountGeneration else { return }
            if pendingLikes[id] == on { pendingLikes[id] = nil }
        }
        savePending()
    }

    private func applyPendingLocally() {
        for (id, on) in pendingLikes {
            if on { likedIds.insert(id) } else { likedIds.remove(id) }
        }
    }

    private func savePending() {
        UserDefaults.standard.set(pendingLikes, forKey: Self.pendingKey)
    }

    private func flushPendingDislikes() async {
        guard !flushingDislikes, !pendingDislikes.isEmpty, network.isOnline, isSignedIn else { return }
        let generation = accountGeneration
        flushingDislikes = true
        defer { if generation == accountGeneration { flushingDislikes = false } }
        let svc = service
        for (id, on) in pendingDislikes {
            do {
                try await svc.setDisliked(on, track: Track(id: id, title: ""))
            } catch where error.isNetworkFailure {
                guard generation == accountGeneration else { return }
                break
            } catch {} // Reject permanent errors.
            guard generation == accountGeneration else { return }
            if pendingDislikes[id] == on { pendingDislikes[id] = nil }
        }
        savePendingDislikes()
    }

    private func savePendingDislikes() {
        UserDefaults.standard.set(pendingDislikes, forKey: Self.pendingDislikesKey)
    }

    private func upsertPendingPlay(_ report: PlayReport) {
        if let idx = pendingPlays.firstIndex(where: { $0.playId == report.playId }) {
            guard pendingPlays[idx].playedSeconds < report.playedSeconds else { return }
            pendingPlays[idx] = report
        } else {
            pendingPlays.append(report)
            if pendingPlays.count > Self.maxPendingPlays {
                pendingPlays.removeFirst(pendingPlays.count - Self.maxPendingPlays)
            }
        }
        savePendingPlays()
    }

    private func removePendingPlay(playId: String, playedSeconds: Double) {
        let before = pendingPlays.count
        pendingPlays.removeAll { $0.playId == playId && $0.playedSeconds <= playedSeconds }
        if pendingPlays.count != before { savePendingPlays() }
    }

    private func flushPendingPlays() async {
        guard !flushingPlays, !pendingPlays.isEmpty, network.isOnline, isSignedIn else { return }
        let generation = accountGeneration
        flushingPlays = true
        defer { if generation == accountGeneration { flushingPlays = false } }
        let svc = service
        while network.isOnline, let report = pendingPlays.first {
            let path = network.generation
            do {
                try await svc.reportPlay(report)
            } catch where error.isNetworkFailure {
                guard generation == accountGeneration else { return }
                // A concurrent flush trigger was skipped while we were awaiting this request.
                if path != network.generation || pendingPlays.first != report { continue }
                break
            } catch {
                #if DEBUG
                print("flushPendingPlays(\(report.trackId)) dropped: \(error)")
                #endif
            }
            guard generation == accountGeneration else { return }
            removePendingPlay(playId: report.playId, playedSeconds: report.playedSeconds)
        }
    }

    private func savePendingPlays() {
        if pendingPlays.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.pendingPlaysKey)
        } else if let data = try? JSONEncoder().encode(pendingPlays) {
            UserDefaults.standard.set(data, forKey: Self.pendingPlaysKey)
        }
    }

    // MARK: Network

    /// React to link changes: drop stale HTTP connections, let quality re-evaluate, flush offline likes.
    private func watchNetwork() {
        networkWatch = Task { [weak self] in
            var last = -1
            while !Task.isCancelled {
                guard let self else { return }
                let gen = self.network.generation
                if gen != last {
                    last = gen
                    if gen > 0 { self.service.resetConnections() }
                    self.quality.linkChanged()
                    // Don't await network I/O here: keep watching so a path change mid-flush isn't missed.
                    if self.network.isOnline { self.syncAccount(refresh: false) }
                }
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    withObservationTracking { _ = self.network.generation } onChange: { c.resume() }
                }
            }
        }
    }

    // MARK: Library helpers

    /// Tracks of a destination: downloads come from the store, the rest from the library
    /// cache/API (cached copy is returned when the network is down).
    func tracks(of destination: Destination) async throws -> [Track] {
        if case .downloads = destination { return store.downloaded }
        return try await library.load(.tracks(destination))
    }

    /// Instant (possibly stale) version of `tracks(of:)`.
    func cachedTracks(of destination: Destination) -> [Track]? {
        if case .downloads = destination { return store.downloaded }
        return library.cached(.tracks(destination))
    }

    static func makeService(token: String?) -> any MusicService {
        guard let token else { return MockMusicService() }
        return (try? RustMusicService(token: token)) ?? MockMusicService()
    }
}

/// OAuth token in the Keychain.
enum TokenStore {
    private static let account = "ym-oauth-token"

    static func load() -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrAccount as String: account,
                                kSecReturnData as String: true]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ token: String) {
        clear()
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrAccount as String: account,
                                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
                                kSecValueData as String: Data(token.utf8)]
        SecItemAdd(q as CFDictionary, nil)
    }

    static func clear() {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
    }
}
