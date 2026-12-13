
// Appended to Player.swift by scripts/test-wave.sh so private storage stays private in production.
@Observable final class NetworkMonitor {
    enum Link { case cellular, wifi, wired, other }
    var isOnline = true
    var generation = 0
    var link = Link.wifi
    var isExpensive = false
    var isConstrained = false
}

final class NowPlaying {
    struct Commands {
        var play, pause, toggle, next, previous: () -> Void
        var seek: (Double) -> Void
        var like, dislike: () -> Void
    }
    func install(_ commands: Commands) {}
    func update(track: Track?, elapsed: Double, duration: Double, playing: Bool) {}
}

final class Radio: MusicService {
    var serial = 0
    var requests: [String] = []
    var sent: [WaveFeedbackReport] = []
    var holdFeedback = false
    var sending: CheckedContinuation<Void, Never>?
    var heldRefill: CheckedContinuation<Void, Never>?
    var holdRefill = false
    var failNext = false

    func waveTracks(stationId: String, queue: [String], sessionId: String?) async throws -> WaveBatch {
        if sessionId == nil { serial += 1 }
        let sid = sessionId ?? "\(stationId)-\(serial)"
        requests.append(sid)
        if sessionId != nil, holdRefill {
            holdRefill = false
            await withCheckedContinuation { heldRefill = $0 }
        }
        let batch = sessionId == nil ? "initial" : "more"
        return WaveBatch(origin: WaveOrigin(sessionId: sid, batchId: batch),
                         tracks: [Track(id: "\(sid)-\(batch)", title: "")])
    }
    func waveFeedback(_ report: WaveFeedbackReport) async throws {
        if holdFeedback {
            holdFeedback = false
            await withCheckedContinuation { sending = $0 }
        }
        if failNext {
            failNext = false
            throw URLError(.timedOut)
        }
        sent.append(report)
    }
    func stream(for track: Track, quality: AudioQuality, codecs: [String]) async throws -> StreamSource {
        try await Task.sleep(for: .seconds(30)) // No media or external I/O.
        fatalError("test timed out")
    }
    func home() async throws -> HomeFeed { fatalError() }
    func search(_ query: String) async throws -> SearchResults { fatalError() }
    func likedTracks() async throws -> [Track] { [] }
    func likedIds() async throws -> [String] { [] }
    func setLiked(_ liked: Bool, track: Track) async throws {}
    func setDisliked(_ disliked: Bool, track: Track) async throws {}
    func myPlaylists() async throws -> [Playlist] { [] }
    func likedAlbums() async throws -> [Album] { [] }
    func likedArtists() async throws -> [Artist] { [] }
    func tracks(of destination: Destination) async throws -> [Track] { [] }
    func reportPlay(_ report: PlayReport) async throws {}
}

extension Player {
    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            precondition(ContinuousClock.now < deadline, "timed out waiting for wave state")
            await Task.yield()
        }
    }

    private func open(_ station: String) async {
        playWave(station)
        await waveTask?.value
        precondition(current != nil && waveStationId == station)
    }

    func exerciseOtherAudio() {
        let tracks = [Track(id: "one", title: ""), Track(id: "two", title: "")]
        play(tracks)
        otherAudioChanged(true)
        precondition(!isPlaying)
        otherAudioChanged(false)
        precondition(isPlaying && index == 0)
        pause()
        otherAudioChanged(true)
        otherAudioChanged(false)
        precondition(!isPlaying)
        resume()
        otherAudioChanged(true)
        pause()
        otherAudioChanged(false)
        precondition(!isPlaying)
        resume()
        otherAudioChanged(true)
        next()
        pause()
        otherAudioChanged(false)
        precondition(!isPlaying && index == 1)
        resume()
        otherAudioChanged(true)
        resetForAccountChange()
        otherAudioChanged(false)
        precondition(!isPlaying && current == nil)
        print("PASS other audio resumes only its own pause and respects manual input and account changes")
    }

    func exercise(_ radio: Radio) async {
        await open("A")
        session = current // Simulate that audio started.
        network.isOnline = false
        play([Track(id: "local", title: "")])
        let offline = pendingWaveFeedback.first!
        guard case .skip = offline.event else { fatalError("missing skip") }
        precondition(offline.origin == WaveOrigin(sessionId: "A-1", batchId: "initial"))
        radio.failNext = true
        network.isOnline = true
        networkChanged()
        await open("A")
        await feedbackTask?.value
        precondition(radio.sent.count == 1 && radio.sent.first?.id == offline.id)
        precondition(radio.sent.first?.timestamp == offline.timestamp && pendingWaveFeedback.isEmpty)
        print("PASS offline skip retains radio session, batch and time across playlist, restart and retry")

        for station in ["B", "B"] {
            radio.holdRefill = true
            refillIfNeeded()
            let old = waveTask!
            await waitUntil { radio.heldRefill != nil }
            await open(station)
            let sid = waveOrigins[0]!.sessionId
            next()
            await waveTask?.value
            precondition(!awaitingRefill && current?.id == "\(sid)-more")
            radio.heldRefill?.resume()
            radio.heldRefill = nil
            await old.value
            precondition(queue.map(\.id) == ["\(sid)-initial", "\(sid)-more"])
            precondition(waveOrigins.map { $0?.batchId } == ["initial", "more"])
        }
        print("PASS slow refill cannot stall another station or pollute a restart of the same station")

        radio.holdFeedback = true
        notifyLikeChanged(queue[0], liked: true)
        await waitUntil { radio.sending != nil }
        await open("C")
        network.isOnline = false
        notifyLikeChanged(current!, liked: true)
        let second = pendingWaveFeedback.last!
        radio.sending?.resume()
        radio.sending = nil
        await feedbackTask?.value
        precondition(radio.sent.last?.origin == WaveOrigin(sessionId: "B-4", batchId: "initial"))
        precondition(pendingWaveFeedback.map(\.id) == [second.id])
        network.isOnline = true
        networkChanged()
        await feedbackTask?.value
        precondition(radio.sent.last?.id == second.id && second.origin.sessionId == "C-5")
        print("PASS completion of old feedback preserves new wave feedback")

        radio.holdFeedback = true
        notifyLikeChanged(current!, liked: false)
        await waitUntil { radio.sending != nil }
        for _ in 0..<50 { notifyLikeChanged(current!, liked: true) }
        let retained = pendingWaveFeedback.map(\.id)
        precondition(retained.count == 50)
        radio.sending?.resume()
        radio.sending = nil
        await feedbackTask?.value
        precondition(radio.sent.suffix(50).map(\.id) == retained)
        print("PASS completion of evicted item cannot remove queue head")

        radio.holdFeedback = true
        notifyLikeChanged(current!, liked: true)
        let old = feedbackTask!
        await waitUntil { radio.sending != nil }
        resetForAccountChange()
        precondition(queue.isEmpty && current == nil && pendingWaveFeedback.isEmpty)
        let other = Radio()
        service = other
        await open("D")
        network.isOnline = false
        notifyLikeChanged(current!, liked: true)
        radio.sending?.resume()
        await old.value
        network.isOnline = true
        networkChanged()
        await feedbackTask?.value
        precondition(other.sent.map { $0.origin.sessionId } == ["D-1"])
        resetForAccountChange()
        print("PASS account change cancels old work without touching the new account")

        await open("E")
        let manual = Track(id: "manual", title: "")
        playNext([manual])
        addToQueue([manual])
        precondition(waveOrigins.count == queue.count && waveOrigins[1] == nil && waveOrigins[2] == nil)
        notifyLikeChanged(manual, liked: true)
        next()
        playbackBegan()
        precondition(makePlayReport(track: manual, played: 20).from == "mobile-own-ymusic")
        next()
        playbackBegan()
        await waveTask?.value
        precondition(other.requests.suffix(2) == ["E-2", "E-2"])
        next()
        precondition(current?.id == "E-2-more")
        await feedbackTask?.value
        precondition(!other.sent.contains { $0.trackId == manual.id })
        resetForAccountChange()
        print("PASS manually inserted tracks get no station feedback or attribution and refilling continues")
    }
}

@main struct Regression {
    static func main() async {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let radio = Radio(), network = NetworkMonitor()
        let settings = AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let quality = QualityController(settings: settings, network: network)
        let dirs = AudioDirectories(support: root, cache: root.appendingPathComponent("Cache"))
        let store = TrackStore(service: radio, settings: settings, network: network, quality: quality, directories: dirs)
        let player = Player(service: radio, store: store, quality: quality, network: network, settings: settings)
        player.exerciseOtherAudio()
        await player.exercise(radio)
    }
}
