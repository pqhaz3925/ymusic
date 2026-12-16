import Foundation
import Observation

@Observable final class NetworkMonitor {
    enum Link { case cellular, wifi, wired, other }
    var isOnline = true
    var generation = 1
    var link = Link.wifi
    var isExpensive = false
    var isConstrained = false
}

protocol MusicService: Sendable {
    func stream(for track: Track, quality: AudioQuality, codecs: [String]) async throws -> StreamSource
}

extension MusicService {
    func stream(for track: Track, quality: AudioQuality) async throws -> StreamSource {
        try await stream(for: track, quality: quality, codecs: [])
    }
}

extension Error {
    var isNetworkFailure: Bool { self is URLError }
}

nonisolated final class FixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.scheme == "test-audio" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let header = request.url?.lastPathComponent == "legacy"
            ? Data([0, 0, 0, 16]) + Data("ftypM4A ".utf8) : Data("fLaC".utf8)
        let data = header + Data(count: 32_768)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Length": String(data.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class FixtureService: MusicService {
    var requests: [String] = []
    var pending: CheckedContinuation<Void, Never>?
    func stream(for track: Track, quality: AudioQuality, codecs: [String]) async throws -> StreamSource {
        precondition(quality == .lossless)
        requests.append(track.id)
        let url = URL(string: "test-audio://cache/" + track.id)!
        if track.id == "stale" {
            await withCheckedContinuation { pending = $0 }
        }
        if track.id == "fallback" || track.id == "stale" {
            return StreamSource(url: url, codec: "aac-mp4", bitrateKbps: 256, quality: .hq)
        }
        return StreamSource(url: url, codec: track.id == "legacy" ? "flac-mp4" : "flac", quality: .lossless)
    }
}

@main struct CacheUpgradeTests {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let dirs = AudioDirectories(support: root, cache: root.appendingPathComponent("Cache"))
        dirs.prepare()
        var saved: [StoredEntry] = []
        for id in ["legacy", "upgrade", "fallback", "untouched", "pinned", "stale"] {
            let quality: AudioQuality = id == "legacy" ? .lossless : .hq
            let kind: StoredEntry.Kind = id == "pinned" ? .download : .cache
            let file = AudioDirectories.name(id, quality) + ".m4a"
            try Data(count: 64).write(to: dirs.directory(kind).appendingPathComponent(file))
            saved.append(StoredEntry(track: Track(id: id, title: id), quality: quality, asked: quality,
                                     codec: "aac-mp4", bitrateKbps: 256, totalBytes: 64, bytes: 64,
                                     complete: true, kind: kind, file: file))
        }
        dirs.save(StoreIndex(entries: saved))
        let service = FixtureService(), network = NetworkMonitor()
        let settings = AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let quality = QualityController(settings: settings, network: network)
        let store = TrackStore(service: service, settings: settings, network: network, quality: quality, directories: dirs)
        store.cacheUpgradesEnabled = true
        func local(_ id: String, _ q: AudioQuality) async throws -> PlayableAsset {
            try await store.playable(for: Track(id: id, title: id), quality: q, allowNetwork: true)
        }
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !condition() {
                precondition(ContinuousClock.now < deadline, "timed out: \(service.requests)")
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        let legacy = try await local("legacy", .lossless)
        precondition(legacy.isLocal && legacy.quality == .hq && legacy.codec == "aac-mp4")
        precondition(store.completedFileURL(for: "legacy", quality: .hq) != nil)
        precondition(store.completedFileURL(for: "legacy", quality: .lossless) == nil)
        print("PASS old AAC fallback is HQ and replays without a new request")

        quality.reportStall()
        for id in ["upgrade", "fallback", "pinned"] {
            let asset = try await local(id, quality.effective)
            precondition(asset.isLocal && asset.quality == .hq)
        }
        network.isExpensive = true
        quality.reset()
        try await Task.sleep(for: .milliseconds(1200))
        precondition(service.requests.isEmpty)
        network.isExpensive = false
        try await waitUntil { store.completedFileURL(for: "upgrade", quality: .lossless) != nil }
        let restored = try await local("upgrade", .lossless)
        let fallback = try await local("fallback", .lossless)
        precondition(restored.isLocal && restored.quality == .lossless && restored.codec == "flac")
        precondition(fallback.isLocal && fallback.quality == .hq)
        precondition(service.requests == ["fallback", "upgrade"])
        precondition(store.isDownloaded("pinned"))
        print("PASS unmetered recovery upgrades only recently played AAC and respects catalog fallback")

        quality.reportStall()
        _ = try await local("untouched", quality.effective)
        quality.reset()
        try await Task.sleep(for: .milliseconds(100))
        settings.upgradeCacheOnWiFi = false
        try await Task.sleep(for: .milliseconds(1100))
        precondition(service.requests == ["fallback", "upgrade"])
        print("PASS user opt-out cancels a pending upgrade")

        settings.upgradeCacheOnWiFi = true
        quality.reportStall()
        _ = try await local("stale", quality.effective)
        quality.reset()
        try await waitUntil { service.pending != nil }
        let replacement = FixtureService()
        store.cacheUpgradesEnabled = false
        store.service = replacement
        store.cacheUpgradesEnabled = true
        service.pending?.resume()
        try await Task.sleep(for: .milliseconds(100))
        precondition(store.gaplessAsset(for: "stale", atLeast: .lossless) == nil)
        let upgraded = try await local("legacy", .lossless)
        try await waitUntil { store.completedFileURL(for: "legacy", quality: .lossless) != nil }
        let flac = store.completedFileURL(for: "legacy", quality: .lossless)!
        precondition(upgraded.quality == .lossless && replacement.requests == ["legacy"])
        precondition(flac != legacy.asset.url)
        let original = try Data(contentsOf: legacy.asset.url)
        precondition(original == Data(count: 64))
        print("PASS switching accounts cancels stale resolves and preserves the old leased AAC path")
    }
}
