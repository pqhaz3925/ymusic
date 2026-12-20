// Run scripts/tests/app-model.sh. No Xcode project, simulator, network or Keychain.
import Foundation
import Observation

let testRoot = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

enum TokenStore {
    static var token: String? = "A"
    static func load() -> String? { token }
    static func save(_ value: String) { token = value }
    static func clear() { token = nil }
}

final class UserDefaults {
    static let standard = UserDefaults()
    var values: [String: Any] = [:]
    func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func set(_ value: Any, forKey key: String) { values[key] = value }
    func removeObject(forKey key: String) { values[key] = nil }
}

extension Error {
    var isNetworkFailure: Bool { self is URLError }
}

@Observable final class NetworkMonitor {
    var generation = 0
    var isOnline = false
}

struct AppSettings {
    var offlineMode = false, autoDownloadLiked = false
}

struct QualityController {
    init(settings: AppSettings, network: NetworkMonitor) {}
    func linkChanged() {}
}

final class TrackStore {
    var downloaded: [Track] = []
    var cacheUpgradesEnabled = false
    var service: any MusicService
    init(service: any MusicService, settings: AppSettings, network: NetworkMonitor, quality: QualityController) {
        self.service = service
    }
    func download(_ tracks: [Track]) {}
}

final class Player {
    var service: any MusicService
    var onReportPlay: ((PlayReport, Bool) -> Void)?
    var onLike: ((Track) -> Void)?
    var onDislike: ((Track) -> Void)?
    var resets = 0
    init(service: any MusicService, store: TrackStore, quality: QualityController, network: NetworkMonitor, settings: AppSettings) {
        self.service = service
    }
    func resetForAccountChange() { resets += 1 }
    func notifyLikeChanged(_ track: Track, liked: Bool) {}
}

protocol MusicService: Sendable {
    func likedIds() async throws -> [String]
    func reportPlay(_ report: PlayReport) async throws
    func setLiked(_ value: Bool, track: Track) async throws
    func setDisliked(_ value: Bool, track: Track) async throws
}

extension MusicService {
    func home() async throws -> HomeFeed { fatalError() }
    func likedTracks() async throws -> [Track] { [] }
    func myPlaylists() async throws -> [Playlist] { [] }
    func likedAlbums() async throws -> [Album] { [] }
    func likedArtists() async throws -> [Artist] { [] }
    func tracks(of: Destination) async throws -> [Track] { [] }
    func resetConnections() {}
}

typealias MockMusicService = RustMusicService
final class RustMusicService: MusicService {
    var requests: [PlayReport] = []
    var gates: [String: CheckedContinuation<Void, any Error>] = [:]
    var blocked: Set<String> = []
    var likes: [String] = []
    var token = ""
    init() {}
    init(token: String) throws { self.token = token }
    func suspendIfNeeded(_ key: String) async throws {
        if blocked.remove(key) != nil {
            try await withCheckedThrowingContinuation { gates[key] = $0 }
        }
    }
    func release(_ key: String, fail: Bool = false) {
        let gate = gates.removeValue(forKey: key)!
        if fail { gate.resume(throwing: URLError(.timedOut)) } else { gate.resume() }
    }
    func reportPlay(_ report: PlayReport) async throws {
        requests.append(report)
        try await suspendIfNeeded("play")
    }
    func likedIds() async throws -> [String] {
        try await suspendIfNeeded("ids")
        return [token]
    }
    func setLiked(_ value: Bool, track: Track) async throws {
        likes.append(track.id)
        try await suspendIfNeeded("like")
    }
    func setDisliked(_ value: Bool, track: Track) async throws {
        likes.append(track.id)
        try await suspendIfNeeded("dislike")
    }
}

nonisolated struct PausedWrite: Codable, Sendable {
    static let encoding = DispatchSemaphore(value: 0)
    static let resume = DispatchSemaphore(value: 0)

    func encode(to encoder: Encoder) throws {
        Self.encoding.signal()
        precondition(Self.resume.wait(timeout: .now() + 3) == .success)
        var container = encoder.singleValueContainer()
        try container.encode("old")
    }
}

@main struct AppModelTests {
    static func report(_ id: String, _ seconds: Double) -> PlayReport {
        PlayReport(playId: id, trackId: id, durationSeconds: 120, playedSeconds: seconds,
                   endPositionSeconds: seconds, fromCache: false, timestamp: "test", from: "test")
    }

    static func wait(_ condition: () -> Bool, line: Int = #line) async {
        let deadline = Date().addingTimeInterval(3)
        while !condition() {
            precondition(Date() < deadline, "timed out at line \(line)")
            await Task.yield()
        }
    }

    static func main() async throws {
        var results = SearchResults()
        precondition(results.isEmpty)
        let first = Track(id: "1", title: "First")
        let second = Track(id: "2", title: "Second")
        let artist = Artist(id: "1", name: "Artist")
        results.append(SearchResults(tracks: [first], artists: [artist]))
        results.append(SearchResults(tracks: [first, second, second], artists: [artist]))
        precondition(!results.isEmpty && results.tracks == [first, second] && results.artists == [artist])
        let saved = Track(id: "3", title: "Test", artists: [.init(id: "9", name: "ICEGERGERT")])
        let local = SearchResults.local(" icegergert ", scope: .all, tracks: [saved, saved],
                                        artists: [], albums: [], playlists: [])
        precondition(local.best?.id == "artist:9" && local.artists.count == 1 && local.tracks == [saved])
        let partial = SearchResults.local("ice", scope: .artist, tracks: [saved], artists: [], albums: [], playlists: [])
        precondition(partial.best == nil && partial.artists.count == 1 && partial.tracks.isEmpty)
        print("PASS search pages retain queue order and deduplicate by category and ID")

        let app = AppModel()
        let defaults = UserDefaults.standard
        let a = app.service as! RustMusicService
        await wait { app.likedIds == ["A"] }
        let oldReport = app.player.onReportPlay!
        let oldLike = app.player.onLike!
        let oldDislike = app.player.onDislike!
        let track = Track(id: "A", title: "old")
        a.blocked = ["play", "like", "dislike", "ids"]
        app.network.isOnline = true
        oldReport(report("A", 60), false)
        oldLike(Track(id: "L", title: "old"))
        oldDislike(Track(id: "D", title: "old"))
        let oldFetch = Task { try await app.library.load(.likedIds) }
        await wait { a.gates.count == 4 }
        app.signOut()
        app.signIn(token: "B")
        let b = app.service as! RustMusicService
        await wait { app.likedIds == ["B"] }
        b.blocked = ["play"]
        app.reportPlay(report("B", 15), persistFirst: true)
        await wait { b.gates["play"] != nil }
        a.release("play", fail: true)
        a.release("like", fail: true)
        a.release("dislike", fail: true)
        a.release("ids")
        do { _ = try await oldFetch.value; fatalError("stale library fetch returned") } catch is CancellationError {}
        oldReport(report("A", 88), false)
        oldLike(track)
        oldDislike(track)
        app.network.generation += 1
        app.reportPlay(report("B", 90), persistFirst: false)
        for _ in 0..<30 { await Task.yield() }
        precondition(b.requests.map(\.playedSeconds) == [15])
        b.release("play")
        await wait { defaults.data(forKey: "ym.pending-plays") == nil }
        precondition(b.requests == [report("B", 15), report("B", 90)])
        precondition(b.likes.isEmpty && app.likedIds == ["B"] && app.library.cached(.likedIds) == ["B"])
        precondition(defaults.values.keys.allSatisfy { !$0.hasPrefix("ym.pending") })
        print("PASS A → sign out → B: late requests, callbacks, cached likes, serialized reports")

        app.network.isOnline = false
        app.reportPlay(report("offline", 15), persistFirst: true)
        precondition(defaults.data(forKey: "ym.pending-plays") != nil)
        app.network.isOnline = true
        app.reportPlay(report("offline", 90), persistFirst: false)
        await wait { defaults.data(forKey: "ym.pending-plays") == nil }
        precondition(b.requests.filter { $0.playId == "offline" } == [report("offline", 90)])
        print("PASS offline checkpoint replaced by final before drain")

        b.blocked = ["play"]
        app.reportPlay(report("late", 15), persistFirst: true)
        await wait { b.gates["play"] != nil }
        app.reportPlay(report("late", 90), persistFirst: false)
        b.release("play", fail: true)
        await wait { defaults.data(forKey: "ym.pending-plays") == nil }
        precondition(b.requests.last == report("late", 90))
        print("PASS interrupted checkpoint cannot overwrite a newer final")

        b.blocked = ["play"]
        app.reportPlay(report("same", 70), persistFirst: false)
        await wait { b.gates["play"] != nil }
        app.reportPlay(report("also-B", 50), persistFirst: true)
        app.signIn(token: "C")
        let c = app.service as! RustMusicService
        c.blocked = ["play"]
        app.reportPlay(report("same", 15), persistFirst: true)
        await wait { c.gates["play"] != nil }
        b.release("play")
        for _ in 0..<30 { await Task.yield() }
        precondition(defaults.data(forKey: "ym.pending-plays") != nil)
        precondition(b.requests.last == report("same", 70) && c.requests == [report("same", 15)])
        c.release("play")
        await wait { defaults.data(forKey: "ym.pending-plays") == nil }
        print("PASS direct switch: late success cannot remove the new login's report")

        let dir = testRoot.appendingPathComponent("Library")
        let unrelated = dir.appendingPathComponent("unrelated.json")
        let cache = dir.appendingPathComponent("liked.json")
        try Data().write(to: unrelated)
        try Data().write(to: cache)
        let key = LibraryKey<PausedWrite>(name: "liked") { _ in PausedWrite() }
        let write = app.library.store(PausedWrite(), for: key)
        precondition(PausedWrite.encoding.wait(timeout: .now() + 3) == .success)
        app.signOut()
        PausedWrite.resume.signal()
        await write.value
        precondition(!FileManager.default.fileExists(atPath: cache.path))
        precondition(FileManager.default.fileExists(atPath: unrelated.path))
        print("PASS wipe: delayed encoder cannot recreate a stale file, unrelated files retained")

        app.signIn(token: "D")
        app.network.isOnline = false
        app.reportPlay(report("survive", 42), persistFirst: true)
        let restored = AppModel()
        let service = restored.service as! RustMusicService
        restored.network.isOnline = true
        restored.network.generation += 1
        await wait { defaults.data(forKey: "ym.pending-plays") == nil }
        precondition(service.requests == [report("survive", 42)])
        print("PASS offline queue survives restart with the same login")
    }
}
