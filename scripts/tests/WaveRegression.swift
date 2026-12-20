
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
    func search(_ query: String, scope: SearchScope, page: UInt32) async throws -> SearchPage { fatalError() }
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

    func exerciseSpatialAudio(_ url: URL) async throws {
        let asset = AVURLAsset(url: url)
        let audio = try await asset.loadTracks(withMediaType: .audio)[0]
        let mix = spectrumMix(for: audio, track: Track(id: "test", title: ""), source: spectrumSource)
        attach(asset, mix: mix)
        defer { teardownItem() }
        await waitUntil { itemReady }
        guard let active = avPlayer.currentItem else { fatalError("missing player item") }
        precondition(active.audioMix?.inputParameters.first?.audioTapProcessor != nil)
        precondition(active.allowedAudioSpatializationFormats == .monoStereoAndMultichannel)
        print("PASS macOS permits stereo and multichannel spatialization with the spectrum tap attached")
    }

    func exerciseGapless(_ fixtures: [Track]) async {
        avPlayer.isMuted = true
        defer { resetForAccountChange() }
        play(Array(fixtures.prefix(2)))
        await waitUntil { prepared != nil }
        precondition(prepared?.player !== avPlayer && prepared?.track == fixtures[1])
        let cancelled = prepared!.player
        pause()
        precondition(cancelled.currentItem == nil && prepared == nil)
        resume()
        seek(to: 0)
        await waitUntil { prepared != nil }
        repeatMode = .one
        precondition(prepared == nil)
        repeatMode = .off
        playNext([fixtures[2]])
        await waitUntil { prepared?.track == fixtures[2] }
        let expected = prepared!
        precondition(expected.item.audioMix?.inputParameters.first?.audioTapProcessor != nil)
        precondition(expected.item.allowedAudioSpatializationFormats == .monoStereoAndMultichannel)
        await waitUntil { self.index == 1 && self.session?.id == fixtures[2].id }
        precondition(avPlayer === expected.player && avPlayer.currentItem === expected.item)
        let drift = (CMClock.hostTimeClock.time - expected.start).seconds - position
        precondition(abs(drift) < 0.1, "handoff clock drift: \(drift) s")
        precondition(spectrumSource === expected.source && audioFormat?.sampleRate == 48_000)
        precondition(analysisURL?.lastPathComponent == "three.caf")
        await waitUntil { prepared != nil }
        settings.gaplessPlayback = false
        refreshAudioPreferences()
        precondition(prepared == nil)
        settings.gaplessPlayback = true
        print("PASS gapless promotion keeps the queued item, DSP, format and playhead across queue edits")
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
    static func checkFormats() {
        let box: [UInt8] = [0, 0, 0, 50] + Array("dfLa".utf8) + [0, 0, 0, 0, 128, 0, 0, 34]
        for bits in [16, 20, 24, 32] {
            var info = [UInt8](repeating: 0, count: 34)
            info[12] = UInt8(0x42 | ((bits - 1) >> 4))
            info[13] = UInt8(((bits - 1) & 15) << 4)
            precondition((box + info).withUnsafeBytes(MacAudioFormat.flacDepth) == bits)
            precondition(info.withUnsafeBytes(MacAudioFormat.flacDepth) == bits)
        }
        precondition(box.withUnsafeBytes(MacAudioFormat.flacDepth) == nil)
        precondition(!MacAudioRoute.isWired(kAudioDeviceTransportTypeBluetooth, headphones: true))
        precondition(!MacAudioRoute.isWired(kAudioDeviceTransportTypeAirPlay, headphones: false))
        precondition(!MacAudioRoute.isWired(kAudioDeviceTransportTypeBuiltIn, headphones: false))
        precondition(MacAudioRoute.isWired(kAudioDeviceTransportTypeBuiltIn, headphones: true))
        precondition(MacAudioRoute.isWired(kAudioDeviceTransportTypeUSB, headphones: false))
        print("PASS FLAC STREAMINFO bit depths and wired-only DAC matching policy")
    }

    static func makeQueue(_ dirs: AudioDirectories) throws -> [Track] {
        dirs.prepare()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 72_000)!
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<2 {
            buffer.floatChannelData![channel].update(repeating: 0, count: Int(buffer.frameLength))
        }
        var entries: [StoredEntry] = []
        for id in ["first", "second", "three"] {
            let url = dirs.cache.appendingPathComponent(id + ".caf")
            var fileSettings = format.settings
            fileSettings[AVLinearPCMIsNonInterleaved] = false
            try AVAudioFile(forWriting: url, settings: fileSettings).write(from: buffer)
            let size = Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize!)
            entries.append(StoredEntry(track: Track(id: id, title: id, durationMs: 1500),
                                       quality: .lossless, asked: .lossless, codec: "pcm",
                                       totalBytes: size, bytes: size, complete: true, file: url.lastPathComponent))
        }
        dirs.save(StoreIndex(entries: entries))
        return entries.map(\.track)
    }

    static func main() async throws {
        checkFormats()
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let radio = Radio(), network = NetworkMonitor()
        let settings = AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let quality = QualityController(settings: settings, network: network)
        let dirs = AudioDirectories(support: root, cache: root.appendingPathComponent("Cache"))
        let fixtures = try makeQueue(dirs)
        let store = TrackStore(service: radio, settings: settings, network: network, quality: quality, directories: dirs)
        let player = Player(service: radio, store: store, quality: quality, network: network, settings: settings)
        try await player.exerciseSpatialAudio(dirs.cache.appendingPathComponent("first.caf"))
        await player.exerciseGapless(fixtures)
        player.exerciseOtherAudio()
        await player.exercise(radio)
    }
}
