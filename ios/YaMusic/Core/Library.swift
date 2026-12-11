import Foundation
import Observation
import os

/// A cacheable piece of the user's library: where to keep it and how to fetch it.
nonisolated struct LibraryKey<Value: Codable & Sendable>: Sendable {
    let name: String
    let fetch: @Sendable (any MusicService) async throws -> Value
}

extension LibraryKey where Value == HomeFeed {
    static var home: Self { .init(name: "home") { try await $0.home() } }
}

extension LibraryKey where Value == [String] {
    static var likedIds: Self { .init(name: "liked-ids") { try await $0.likedIds() } }
}

extension LibraryKey where Value == [Playlist] {
    static var playlists: Self { .init(name: "playlists") { try await $0.myPlaylists() } }
}

extension LibraryKey where Value == [Album] {
    static var likedAlbums: Self { .init(name: "liked-albums") { try await $0.likedAlbums() } }
}

extension LibraryKey where Value == [Artist] {
    static var likedArtists: Self { .init(name: "liked-artists") { try await $0.likedArtists() } }
}

extension LibraryKey where Value == [Track] {
    static var liked: Self { .init(name: "liked") { try await $0.likedTracks() } }

    /// Track list of a playlist / album / artist / history. (`.liked` maps to `liked`.)
    static func tracks(_ d: Destination) -> Self {
        let id: String
        switch d {
        case .liked: return .liked
        case .history: id = "history"
        case .downloads: id = "downloads"
        case .playlist(let p): id = "playlist-\(p.id)"
        case .album(let a): id = "album-\(a.id)"
        case .artist(let a): id = "artist-\(a.id)"
        }
        return .init(name: "tracks-\(id)") { try await $0.tracks(of: d) }
    }
}

/// Disk-backed cache of library data, so the app opens instantly and still has something
/// to show (and play) with no network.
///
/// Usage from a view:
/// ```swift
/// if let cached = app.library.cached(.liked) { tracks = cached }      // instant
/// if let fresh = try? await app.library.load(.liked) { tracks = fresh } // then refresh
/// ```
/// `load` throws only when the fetch failed *and* there is nothing cached.
@Observable
final class Library {
    var service: any MusicService

    @ObservationIgnored private let dir: URL
    @ObservationIgnored private var memory: [String: Any] = [:]
    // A wipe invalidates in-flight fetches and detached encoders. Only the final atomic
    // write must be mutually exclusive with the wipe, not potentially slow JSON encoding.
    @ObservationIgnored private let generation = OSAllocatedUnfairLock(initialState: 0)

    init(service: any MusicService) {
        self.service = service
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        dir = base.appendingPathComponent("Library", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    /// Last known value, without touching the network.
    func cached<T>(_ key: LibraryKey<T>) -> T? {
        if let hit = memory[key.name] as? T { return hit }
        guard let data = try? Data(contentsOf: file(key.name)),
              let value = try? JSONDecoder().decode(T.self, from: data) else { return nil }
        memory[key.name] = value
        return value
    }

    /// Fetch and remember. On a connectivity failure falls back to the cached value if there is one.
    func load<T>(_ key: LibraryKey<T>) async throws -> T {
        let owner = generation.withLock { $0 }
        let value: T
        do {
            value = try await key.fetch(service)
        } catch {
            guard generation.withLock({ $0 == owner }) else { throw CancellationError() }
            if error.isNetworkFailure, let stale = cached(key) { return stale }
            throw error
        }
        guard generation.withLock({ $0 == owner }) else { throw CancellationError() }
        store(value, for: key)
        return value
    }

    /// Replace a cached value locally (e.g. after an optimistic like).
    @discardableResult
    func store<T>(_ value: T, for key: LibraryKey<T>) -> Task<Void, Never> {
        memory[key.name] = value
        let url = file(key.name)
        let owner = generation.withLock { $0 }
        return Task.detached(priority: .utility) { [generation] in
            guard let data = try? JSONEncoder().encode(value) else { return }
            generation.withLock { current in
                guard current == owner else { return }
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    /// Drop everything (sign-out).
    func wipe() {
        memory.removeAll()
        generation.withLock { $0 += 1 }
        // On unsandboxed macOS this directory is not exclusive to the app.
        let names = ["home", "liked", "liked-ids", "playlists", "liked-albums", "liked-artists",
                     "tracks-history", "tracks-downloads"]
        let prefixes = ["tracks-playlist-", "tracks-album-", "tracks-artist-"]
        for url in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            let name = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "json",
                  names.contains(name) || prefixes.contains(where: name.hasPrefix),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func file(_ name: String) -> URL {
        let safe = name.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }
        return dir.appendingPathComponent(String(safe) + ".json")
    }
}
