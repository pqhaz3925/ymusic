import AVFoundation
import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#elseif os(macOS)
import AppKit
import CoreAudio
#endif

/// Playback engine. Public API is fixed (UI codes against it).
/// Pipeline: `TrackStore` asset (file on disk or cache-through stream) -> `AVPlayerItem` -> `AVPlayer`.
/// On Mac a second player can preroll a fully cached successor for a clock-scheduled handoff.
///
/// Nothing here runs per frame. State follows KVO and notifications; the clock is a 0.5 s time
/// observer that exists only while the app is in the foreground; the spectrum is computed on the
/// audio thread by a tap, and only while a visualiser is on screen.
@Observable
final class Player {
    var service: any MusicService

    private(set) var queue: [Track] = []
    private(set) var index: Int = 0
    /// What the user asked for: stays true while buffering, stalled or retrying.
    private(set) var isPlaying = false
    /// Refreshed twice a second in the foreground and on every state change; not in the background.
    private(set) var elapsed: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    /// Band energies for the wave backdrop (polled by the renderer, not observed).
    private(set) var spectrumSource = SpectrumSource()
    /// Station id when playing "My Wave", else nil.
    private(set) var waveStationId: String?
    /// True while the current track is being fetched, or playback waits for data.
    private(set) var buffering = false

    /// What is actually playing (set when a track starts).
    private(set) var currentQuality: AudioQuality?
    /// `flac-mp4`, `aac-mp4`, `he-aac-mp4`, … (may be empty).
    private(set) var currentCodec = ""
    private(set) var currentBitrateKbps: Int?
    /// The current track plays from a file on disk (download or cache): no network involved.
    private(set) var isLocalPlayback = false
    /// Short user-facing status, e.g. "Нет сети — играет скачанное". `nil` = nothing to say.
    private(set) var notice: String?

    enum RepeatMode: Sendable { case off, all, one }
    var repeatMode: RepeatMode = .off {
        didSet {
            #if os(macOS)
            if repeatMode != oldValue { prefetchNext() }
            #endif
        }
    }

    var current: Track? { queue.indices.contains(index) ? queue[index] : nil }
    var progress: Double { duration > 0 ? elapsed / duration : 0 }

    /// Output volume, 0...1. Not observed, not persisted.
    var volume: Float {
        get { avPlayer.volume }
        set {
            avPlayer.volume = newValue
            #if os(macOS)
            prepared?.player.volume = avPlayer.volume
            MacDSP.shared.playerVolume = Double(avPlayer.volume)
            #endif
        }
    }

    /// Hooks wired by `AppModel` for offline-safe reporting and account-level likes/dislikes.
    @ObservationIgnored var onReportPlay: ((PlayReport, Bool) -> Void)?
    @ObservationIgnored var onLike: ((Track) -> Void)?
    @ObservationIgnored var onDislike: ((Track) -> Void)?

    // MARK: Internals

    // The "downloaded only" switch is not a network failure: say which of the two it is.
    private static let noticeNoNetPlayingDownloaded = "Нет сети — играет скачанное"
    private static let noticeNoNet = "Нет сети. Скачанные треки — в Коллекции"
    private static let noticeModePlayingDownloaded = "Офлайн-режим — играет скачанное"
    private static let noticeMode = "Офлайн-режим: трек не скачан"
    private static var playingDownloadedNotices: Set<String> { [noticeNoNetPlayingDownloaded, noticeModePlayingDownloaded] }
    private var noticePlayingDownloaded: String {
        settings.offlineMode ? Self.noticeModePlayingDownloaded : Self.noticeNoNetPlayingDownloaded
    }
    private var noticeOffline: String { settings.offlineMode ? Self.noticeMode : Self.noticeNoNet }
    private static let noticeWaiting = "Нет сети — ждём соединения"
    /// Delays before retrying a failed track in place.
    private static let backoff: [Double] = [0.5, 1.5, 3]

    /// Work parked until the network returns.
    private enum Deferred {
        /// Start the current track from the top.
        case startTrack
        /// Go on past the current track (a wave waiting for its refill).
        case advance
        /// (Re)start a wave that couldn't fetch its first tracks.
        case wave(String)
        /// Continue a track that died mid-way; only if nothing else happened since.
        case load(Track, generation: Int)
    }

    private let store: TrackStore
    private let quality: QualityController
    private let network: NetworkMonitor
    private let settings: AppSettings
    #if os(macOS)
    private(set) var audioFormat: MacAudioFormat?
    // The lookup key can differ from the encoded format on a legacy cache hit.
    private var renditionQuality: AudioQuality?
    var analysisURL: URL? {
        guard let current, let renditionQuality else { return nil }
        return store.completedFileURL(for: current.id, quality: renditionQuality)
    }

    private struct PreparedItem {
        let index: Int
        let track: Track
        let playable: PlayableAsset
        let format: MacAudioFormat?
        let source: SpectrumSource
        let player: AVPlayer
        let item: AVPlayerItem
        let start: CMTime
    }
    @ObservationIgnored private var prepared: PreparedItem?
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    #endif
    private var avPlayer = AVPlayer()
    private let nowPlaying = NowPlaying()
    /// Tells whoever draws the spectrum where the playhead is.
    private var playhead: PlayheadClock { spectrumSource.clock }

    // Current item.
    @ObservationIgnored private var item: AVPlayerItem?
    /// `item` reached `readyToPlay` at least once, so its clock means something.
    @ObservationIgnored private var itemReady = false
    /// Keeps the store's streaming machinery alive for as long as `item` is.
    @ObservationIgnored private var retainer: AnyObject?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var itemObservers: [any NSObjectProtocol] = []
    @ObservationIgnored private var playerObservations: [NSKeyValueObservation] = []
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var clockInstalled = false

    /// Bumped whenever what should be sounding changes (new track, reload, stop). Every async
    /// continuation captures it and backs off when it is stale, so rapid skips can't play an old track.
    @ObservationIgnored private var generation = 0
    /// No track in progress (never started, queue finished, or parked offline).
    @ObservationIgnored private var idle = true
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var stallTask: Task<Void, Never>?
    /// Where the next item built for the current track begins.
    @ObservationIgnored private var resumePosition: TimeInterval = 0
    /// Target of a seek that hasn't landed yet (the player still reports the old time).
    @ObservationIgnored private var seekTarget: TimeInterval?
    @ObservationIgnored private var seekSerial = 0

    // The listen in progress.
    /// The track that actually produced sound; `nil` until it does.
    @ObservationIgnored private var session: Track?
    /// Stable UUID for the active listen so checkpoint + final reports deduplicate on the server.
    @ObservationIgnored private var sessionPlayId: String?
    /// May differ from the active station for a manually queued track. Capture before index advances.
    @ObservationIgnored private var sessionStationId: String?
    /// Highest `playedSeconds` already checkpointed for `session` (prevents duplicate sends).
    @ObservationIgnored private var lastCheckpointPlayed: TimeInterval = 0
    /// Seconds heard before `segmentStart` (seeks and reloads split a listen into segments).
    @ObservationIgnored private var listened: TimeInterval = 0
    @ObservationIgnored private var segmentStart: TimeInterval = 0
    /// In-place retries spent on the current track / tracks given up on in a row.
    @ObservationIgnored private var retries = 0
    @ObservationIgnored private var failures = 0

    // Weak network.
    /// A stream's URL or header is being fetched: no item yet, but already waiting for data.
    @ObservationIgnored private var loadingStream = false
    /// Quality requested by the current `load(_:)` before `adopt(_:)` sets `currentQuality`.
    @ObservationIgnored private var requestedQuality: AudioQuality?
    @ObservationIgnored private var stallReported = false
    /// When the current item last ran out of data mid-play.
    @ObservationIgnored private var lastDry: ContinuousClock.Instant?
    @ObservationIgnored private var pushTask: Task<Void, Never>?
    @ObservationIgnored private var pauseNudgeTask: Task<Void, Never>?
    @ObservationIgnored private var localStallTask: Task<Void, Never>?
    /// The stall outlived the downgrade deadline; a path change is worth a reload.
    @ObservationIgnored private var stalledLong = false
    /// Backstop for an item that neither plays nor fails. Outlives short bursts of sound.
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    /// Since when sound has been coming out without a break.
    @ObservationIgnored private var soundSince: ContinuousClock.Instant?
    /// What to do once the network is usable again. Dropped by any newer transport action.
    @ObservationIgnored private var whenOnline: Deferred?
    @ObservationIgnored private var networkWatch: Task<Void, Never>?

    // First fetch and refills are mutually exclusive. Cancelling the owning task invalidates
    // that wave even if its replacement uses the very same station id.
    @ObservationIgnored private var waveTask: Task<Void, Never>?
    @ObservationIgnored private var awaitingRefill = false
    /// One per position during a wave. Manual additions have no rotor origin.
    @ObservationIgnored private var waveOrigins: [WaveOrigin?] = []
    @ObservationIgnored private var pendingWaveFeedback: [WaveFeedbackReport] = []
    @ObservationIgnored private var feedbackTask: Task<Void, Never>?

    @ObservationIgnored private var resumeAfterInterruption = false
    #if os(macOS)
    @ObservationIgnored private var routeRecoveryTask: Task<Void, Never>?
    @ObservationIgnored private var needsMacRebind = false
    @ObservationIgnored private var pausedForOtherAudio = false
    #endif

    init(service: any MusicService, store: TrackStore, quality: QualityController,
         network: NetworkMonitor, settings: AppSettings) {
        self.service = service
        self.store = store
        self.quality = quality
        self.network = network
        self.settings = settings
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        #endif
        // The store's loader can die without the item ever failing (the player just plays
        // out its buffer and waits): it tells us instead.
        store.onStreamFailure = { [weak self] trackId, _ in self?.streamFailed(trackId) }
        configurePlayer()
        installRemoteCommands()
        observeSession()
        observeAppLifecycle()
        watchNetwork()
    }

    private func configurePlayer() {
        #if os(macOS)
        MacDSP.shared.playerVolume = Double(avPlayer.volume)
        #endif
        avPlayer.automaticallyWaitsToMinimizeStalling = true
        avPlayer.actionAtItemEnd = .pause
        // Audio-only: AirPlay goes through the audio route, which keeps the tap working.
        avPlayer.allowsExternalPlayback = false
        observePlayer()
        if clockInstalled { installClock() }
    }

    // MARK: Public API

    /// An account switch must not let late network work use the replacement service.
    func resetForAccountChange() {
        feedbackTask?.cancel()
        feedbackTask = nil
        pendingWaveFeedback.removeAll()
        cancelWave()
        session = nil
        queue = []
        index = 0
        duration = 0
        failures = 0
        notice = nil
        resumeAfterInterruption = false
        #if os(macOS)
        pausedForOtherAudio = false
        routeRecoveryTask?.cancel()
        routeRecoveryTask = nil
        #endif
        clearStreamInfo()
        finishQueue()
    }

    private func cancelWave() {
        waveTask?.cancel()
        waveTask = nil
        waveStationId = nil
        waveOrigins.removeAll()
        awaitingRefill = false
    }

    func playWave(_ stationId: String) {
        reportLeaving(finished: false)
        closeSession()
        cancelWave()
        generation += 1
        teardownItem()
        waveStationId = stationId
        queue = []
        index = 0
        idle = false
        awaitingRefill = false
        whenOnline = nil
        failures = 0
        isPlaying = true
        duration = 0
        resetPosition()
        clearStreamInfo()
        updateBuffering()
        guard networkUsable else {
            parkOffline(resume: .wave(stationId))
            return
        }
        let svc = service
        waveTask = Task {
            guard !Task.isCancelled else { return }
            let batch: WaveBatch
            do {
                batch = try await svc.waveTracks(stationId: stationId, queue: [], sessionId: nil)
            } catch {
                guard !Task.isCancelled else { return }
                waveTask = nil
                if !networkUsable || error.isNetworkFailure { parkOffline(resume: .wave(stationId)) }
                else { finishQueue() }
                return
            }
            guard !Task.isCancelled else { return }
            waveTask = nil
            guard !batch.tracks.isEmpty else { finishQueue(); return }
            queue = batch.tracks
            waveOrigins = Array(repeating: batch.origin, count: queue.count)
            index = 0
            start(autoplay: isPlaying)
        }
    }

    func play(_ tracks: [Track], startAt: Int = 0) {
        guard !tracks.isEmpty else { return }
        reportLeaving(finished: false)
        closeSession()
        cancelWave()
        queue = tracks
        index = min(max(startAt, 0), tracks.count - 1)
        failures = 0
        start()
    }

    /// Jump to an entry in the current queue without dropping an active wave session.
    func select(index target: Int) {
        guard queue.indices.contains(target) else { return }
        if target == index, !idle {
            if !isPlaying { resume() }
            return
        }
        reportLeaving(finished: false)
        index = target
        failures = 0
        start()
    }

    /// Insert right after the current track.
    func playNext(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        if queue.isEmpty {
            play(tracks)
        } else {
            let insertion = min(index + 1, queue.count)
            queue.insert(contentsOf: tracks, at: insertion)
            if waveStationId != nil {
                waveOrigins.insert(contentsOf: repeatElement(nil, count: tracks.count), at: insertion)
            }
            prefetchNext()
        }
    }

    /// Append to the end of the queue.
    func addToQueue(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        if queue.isEmpty {
            play(tracks)
        } else {
            let wasLast = index == queue.count - 1
            queue.append(contentsOf: tracks)
            if waveStationId != nil {
                waveOrigins.append(contentsOf: repeatElement(nil, count: tracks.count))
            }
            if wasLast { prefetchNext() }
        }
    }

    func togglePlay() {
        if isPlaying { pause() } else { resume() }
    }

    func next() {
        reportLeaving(finished: false)
        advance()
    }

    func previous() {
        // `position`, not `elapsed`: the latter isn't kept fresh in the background.
        if position > 3 || index == 0 {
            seek(to: 0)
        } else {
            reportLeaving(finished: false)
            index -= 1
            start()
        }
    }

    func seek(to seconds: TimeInterval) {
        guard !idle, current != nil else { return }
        #if os(macOS)
        cancelPreparation()
        #endif
        let t = max(0, min(seconds, max(duration - 0.1, 0)))
        listened += max(0, position - segmentStart)
        segmentStart = t
        // Also where a reload (or an item still being fetched) will begin.
        resumePosition = t
        elapsed = t
        playhead.stop()
        if let item {
            let time = CMTime(seconds: t, preferredTimescale: 600)
            let tol = isLocalPlayback ? CMTime.zero : CMTime(seconds: 0.25, preferredTimescale: 600)
            seekSerial += 1
            let serial = seekSerial
            seekTarget = t
            item.seek(to: time, toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
                Task { @MainActor [weak self] in self?.seekFinished(serial) }
            }
        }
        publishNowPlaying()
    }

    func dislikeCurrent() {
        guard let track = current else { return }
        let played = currentPlayedSeconds
        if waveStationId != nil {
            sendWaveFeedback(.dislike(playedSeconds: played), track: track)
        }
        onDislike?(track)
        advance()
    }

    /// Inform the active wave session when a track from its queue is liked or unliked.
    func notifyLikeChanged(_ track: Track, liked: Bool) {
        guard waveStationId != nil else { return }
        sendWaveFeedback(liked ? .like : .unlike, track: track)
    }

    // MARK: Transport

    #if os(macOS)
    /// Keep the system-audio tap alive for an automatically paused track, not a manual pause.
    var needsOtherAudioMonitor: Bool { isPlaying || pausedForOtherAudio }

    /// Only undo our own pause. Even a second pause from a media key cancels the resume.
    func otherAudioChanged(_ active: Bool) {
        if active {
            guard isPlaying else { return }
            pause()
            pausedForOtherAudio = true
        } else if pausedForOtherAudio {
            pausedForOtherAudio = false
            if !idle && !isPlaying { resume() }
        }
    }
    #endif

    func pause() {
        #if os(macOS)
        cancelPreparation()
        pausedForOtherAudio = false
        #endif
        pauseNudgeTask?.cancel(); pauseNudgeTask = nil
        avPlayer.pause()
        // Parked offline: a pause means "don't start by yourself when the network is back".
        if idle { whenOnline = nil }
        guard isPlaying else { return }
        isPlaying = false
        elapsed = position
        endStall()
        updateBuffering()
        publishNowPlaying()
    }

    func resume() {
        #if os(macOS)
        pausedForOtherAudio = false
        #endif
        if idle {
            // Nothing loaded (queue finished, or parked offline): start over.
            if current != nil { start() } else if let station = waveStationId { playWave(station) }
            return
        }
        // Mid-fetch / mid-retry there is no item yet; it starts by itself once it arrives.
        isPlaying = true
        #if os(macOS)
        if needsMacRebind, item != nil {
            needsMacRebind = false
            reload()
            return
        }
        #endif
        if item != nil {
            activateSession()
            go()
        }
        updateBuffering()
        publishNowPlaying()
    }

    /// Begin the current queue entry from the top. `autoplay: false` keeps a pause the user asked for
    /// when the start isn't their doing (a refill landing, a failed track being skipped).
    private func start(autoplay: Bool = true) {
        closeSession()
        generation += 1
        teardownItem()
        guard let track = current else { finishQueue(); return }
        idle = false
        awaitingRefill = false
        whenOnline = nil
        retries = 0
        isPlaying = autoplay
        duration = Double(track.durationMs) / 1000
        resetPosition()
        clearStreamInfo()
        updateBuffering()
        publishNowPlaying()
        load(track)
    }

    /// Ask the store for something playable and hand it to the player. Used for a fresh start
    /// and for every retry / quality change (those resume at `resumePosition`).
    private func load(_ track: Track) {
        let gen = generation
        // Restoring quality needs nothing special: every (re)start takes whatever the
        // controller allows right now.
        let wanted = quality.effective
        let allowNetwork = networkUsable
        requestedQuality = wanted
        // Track URL resolution under the stall clock & watchdog too, so a hung API socket on
        // mobile internet still downgrades, reacts to path changes, and recovers.
        if allowNetwork, !store.hasLocalCopy(track.id) {
            loadingStream = true
            beginStall(confirmed: false)
        }
        loadTask?.cancel()
        loadTask = Task {
            guard !Task.isCancelled, gen == generation else { return }
            do {
                let playable = try await store.playable(for: track, quality: wanted, allowNetwork: allowNetwork)
                guard gen == generation else { return }
                adopt(playable)
                // The tap has to be on the item before it plays (adding it later restarts the
                // audio pipeline: an audible gap) and it needs the asset's audio track. The item
                // needs that same header anyway, so waiting for it here costs no time.
                let audio = try await playable.asset.loadTracks(withMediaType: .audio).first
                guard gen == generation else { return }
                #if os(macOS)
                let format: MacAudioFormat? = if let audio { await MacAudioFormat.read(audio) } else { nil }
                guard gen == generation else { return }
                if let format { await MacAudioRoute.shared.match(format.sampleRate) }
                guard gen == generation else { return }
                applyFormat(format)
                #endif
                let mix = audio.flatMap { spectrumMix(for: $0, track: track, source: spectrumSource) }
                attach(playable.asset, mix: mix)
            } catch {
                guard gen == generation else { return }
                loadFailed(error, track: track)
            }
        }
    }

    /// The store answered: this is what will play. Its header is fetched next.
    private func adopt(_ playable: PlayableAsset) {
        #if os(macOS)
        renditionQuality = playable.quality
        audioFormat = nil
        #endif
        retainer = playable.retainer
        currentQuality = playable.quality
        currentCodec = playable.codec
        currentBitrateKbps = playable.bitrateKbps
        isLocalPlayback = playable.isLocal
        if playable.isLocal {
            loadingStream = false
            endStall()
        } else {
            // No item yet, so the player can't tell us it is waiting: a slow header is a stall too.
            loadingStream = true
            beginStall(confirmed: false)
        }
    }

    private func makeItem(_ asset: AVURLAsset, mix: AVAudioMix?) -> AVPlayerItem {
        let item = AVPlayerItem(asset: asset)
        #if os(macOS)
        // Audio-only items default to multichannel. Let macOS spatialize stereo
        // too, respecting the listener's choice in Control Center.
        item.allowedAudioSpatializationFormats = .monoStereoAndMultichannel
        #endif
        item.audioMix = mix
        return item
    }

    private func attach(_ asset: AVURLAsset, mix: AVAudioMix?) {
        let gen = generation
        let item = makeItem(asset, mix: mix)
        self.item = item
        loadingStream = false
        lastDry = nil
        if resumePosition > 0 {
            // Keep `seekTarget` until the seek lands so `position` never transiently reads 0
            // during a quality-downgrade or stall reload.
            seekSerial += 1
            let serial = seekSerial
            let target = resumePosition
            seekTarget = target
            let tol = isLocalPlayback ? CMTime.zero : CMTime(seconds: 0.5, preferredTimescale: 600)
            item.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                      toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
                Task { @MainActor [weak self] in self?.seekFinished(serial) }
            }
        }
        observe(item, generation: gen)
        avPlayer.replaceCurrentItem(with: item)
        if isPlaying {
            activateSession()
            go()
        }
        updateBuffering()
    }

    /// Start (or resume) sound as soon as there is anything to play.
    ///
    /// Plain `play()` leaves the decision to `AVPlayer`, and with progressive downloads it is
    /// very cautious: it wants about half a minute buffered, which on a link twice as fast as
    /// the bitrate means 15-18 s of silence before every track. `playImmediately` starts with
    /// the first few seconds instead. Automatic waiting stays on, so if the data does run out
    /// the player falls back to waiting by itself (see `itemStalled`).
    private func go() {
        avPlayer.playImmediately(atRate: 1)
    }

    /// Stop sound and forget the item. Callers bump `generation` first.
    private func teardownItem() {
        #if os(macOS)
        cancelPreparation()
        #endif
        loadTask?.cancel(); loadTask = nil
        retryTask?.cancel(); retryTask = nil
        pauseNudgeTask?.cancel(); pauseNudgeTask = nil
        #if os(macOS)
        needsMacRebind = false
        #endif
        loadingStream = false
        requestedQuality = nil
        endStall()
        watchdog?.cancel()
        watchdog = nil
        soundSince = nil
        statusObservation?.invalidate()
        statusObservation = nil
        for observer in itemObservers { NotificationCenter.default.removeObserver(observer) }
        itemObservers = []
        seekSerial += 1
        seekTarget = nil
        itemReady = false
        playhead.stop()
        retainer = nil
        guard let old = item else { return }
        avPlayer.pause()
        avPlayer.replaceCurrentItem(with: nil)
        // Lets go of the tap (and its analyser) now rather than whenever the item is freed.
        old.audioMix = nil
        item = nil
    }

    private func advance(autoplay: Bool = true) {
        if index + 1 < queue.count {
            index += 1
            start(autoplay: autoplay)
        } else if waveStationId != nil {
            // Wave ran dry: hold in buffering state until the refill lands.
            closeSession()
            generation += 1
            teardownItem()
            idle = false
            awaitingRefill = true
            whenOnline = nil
            isPlaying = autoplay
            resetPosition()
            updateBuffering()
            refillIfNeeded()
        } else if repeatMode == .all, !queue.isEmpty {
            index = 0
            start(autoplay: autoplay)
        } else {
            finishQueue()
        }
    }

    private func finishQueue() {
        #if os(macOS)
        MacAudioRoute.shared.restore()
        #endif
        closeSession()
        generation += 1
        teardownItem()
        idle = true
        awaitingRefill = false
        whenOnline = nil
        isPlaying = false
        resetPosition()
        updateBuffering()
        publishNowPlaying()
    }

    private func resetPosition() {
        resumePosition = 0
        segmentStart = 0
        elapsed = 0
    }

    private func clearStreamInfo() {
        #if os(macOS)
        audioFormat = nil
        renditionQuality = nil
        #endif
        currentQuality = nil
        currentCodec = ""
        currentBitrateKbps = nil
        isLocalPlayback = false
    }

    // MARK: Player events

    private func observePlayer() {
        // KVO may fire off the main thread, and mid-mutation: hop, then read the live state.
        playerObservations = [
            avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.timeControlChanged() }
            },
            avPlayer.observe(\.reasonForWaitingToPlay, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.timeControlChanged() }
            },
            avPlayer.observe(\.status, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.playerStatusChanged() }
            },
        ]
    }

    private func playerStatusChanged() {
        guard avPlayer.status == .failed else { return }
        recreatePlayer()
    }

    /// Replace a dead `AVPlayer` (after `.failed`, `mediaserverd` or `coreaudiod` restart)
    /// and resume the current track from where it was.
    private func recreatePlayer() {
        let savedVolume = avPlayer.volume
        let shouldResume = !idle && current != nil
        let at = shouldResume ? position : 0
        if shouldResume {
            listened += max(0, at - segmentStart)
            generation += 1
            teardownItem()
            resumePosition = at
            segmentStart = at
        } else {
            teardownItem()
        }
        let replacement = AVPlayer()
        replacement.volume = savedVolume
        replacePlayer(replacement)
        if shouldResume, let track = current {
            updateBuffering()
            if !waitsForNetwork(track) { load(track) }
        }
    }

    private func replacePlayer(_ replacement: AVPlayer) {
        let hadClock = clockInstalled
        removeClock()
        playerObservations.forEach { $0.invalidate() }
        playerObservations = []
        avPlayer = replacement
        clockInstalled = hadClock
        configurePlayer()
    }

    private func observe(_ item: AVPlayerItem, generation gen: Int) {
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.itemStatusChanged(gen) }
        }
        // No `queue: .main` for anything AVFoundation posts: that makes the posting thread wait
        // for the main thread, and it may be holding a lock the main thread is about to want.
        let nc = NotificationCenter.default
        itemObservers = [
            nc.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: nil) { [weak self] _ in
                Task { @MainActor [weak self] in self?.itemEnded(gen) }
            },
            nc.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: nil) { [weak self] _ in
                Task { @MainActor [weak self] in self?.itemFailed(gen) }
            },
            nc.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: item, queue: nil) { [weak self] _ in
                Task { @MainActor [weak self] in self?.itemStalled(gen) }
            },
        ]
    }

    private func itemStatusChanged(_ gen: Int) {
        guard gen == generation, let item else { return }
        switch item.status {
        case .readyToPlay:
            if !itemReady, let timebase = item.timebase {
                // The exact moment sound starts or stops: drives `buffering`, the stall clock
                // and the analyser's clock. Posted with the timebase locked: hop, never touch
                // the timebase in place.
                itemObservers.append(NotificationCenter.default.addObserver(
                    forName: CMTimebase.effectiveRateChanged, object: timebase, queue: nil) { [weak self] _ in
                        Task { @MainActor [weak self] in self?.timeControlChanged() }
                    })
            }
            itemReady = true
            let d = item.duration.seconds
            if d.isFinite, d > 0 { duration = d }
            // The push given at attach time doesn't always survive until the item is ready.
            if isPlaying, !isAdvancing { go() }
            timeControlChanged()
            publishNowPlaying()
        case .failed:
            recover()
        default:
            break
        }
    }

    /// The player's status or the item's clock changed. Reads the live state, so it doesn't
    /// matter which event brought us here or how late.
    private func timeControlChanged() {
        guard item != nil else { return }
        #if os(macOS)
        if !isAdvancing, position < duration - 0.1 { cancelPreparation() }
        #endif
        switch avPlayer.timeControlStatus {
        case .playing:
            pauseNudgeTask?.cancel(); pauseNudgeTask = nil
            // After `playImmediately` the status says "playing" before any sound: trust the clock.
            if isAdvancing {
                if soundSince == nil { soundSince = .now }
                endStall()
                playbackBegan()
            } else {
                beginStall(confirmed: false)
            }
        case .waitingToPlayAtSpecifiedRate:
            pauseNudgeTask?.cancel(); pauseNudgeTask = nil
            // Catch `.evaluatingBufferingRate` and `nil` as well as `.toMinimizeStalls`.
            if isPlaying { beginStall(confirmed: false) }
        case .paused:
            if isPlaying {
                // AVPlayer paused on its own (macOS audio route hiccup, CoreAudio glitch,
                // missed startup push): nudge it and arm recovery instead of staying silent.
                beginStall(confirmed: false)
                schedulePauseNudge()
            } else {
                pauseNudgeTask?.cancel(); pauseNudgeTask = nil
                endStall()
            }
        @unknown default:
            break
        }
        syncPlayhead()
        updateBuffering()
    }

    private func schedulePauseNudge() {
        guard pauseNudgeTask == nil else { return }
        let gen = generation
        pauseNudgeTask = Task {
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, gen == generation else { return }
            pauseNudgeTask = nil
            guard isPlaying, item != nil, avPlayer.timeControlStatus == .paused else { return }
            activateSession()
            go()
        }
    }

    /// The item's clock is running: sound is actually coming out.
    private var isAdvancing: Bool {
        guard itemReady, let timebase = item?.timebase else { return false }
        return avPlayer.timeControlStatus == .playing && timebase.effectiveRate != 0
    }

    /// Sound is coming out. The first time for a track, that's its start.
    private func playbackBegan() {
        // Notices are all about a missing network; only "playing downloaded" still holds.
        if notice != nil, !(notice.map(Self.playingDownloadedNotices.contains) == true && isLocalPlayback && !networkUsable) {
            notice = nil
        }
        guard session == nil, let track = current else { return }
        session = track
        sessionStationId = waveOrigins.indices.contains(index) && waveOrigins[index] != nil ? waveStationId : nil
        sessionPlayId = UUID().uuidString.lowercased()
        lastCheckpointPlayed = 0
        failures = 0
        sendWaveFeedback(.trackStarted, track: track)
        refillIfNeeded()
        prefetchNext()
    }

    private func itemEnded(_ gen: Int) {
        guard gen == generation else { return }
        #if os(macOS)
        if promotePreparedItem() { return }
        #endif
        reportLeaving(finished: true)
        guard repeatMode == .one, let item else { advance(); return }
        // Same item again: no refetch. The next `.playing` opens a new listen.
        closeSession()
        resetPosition()
        seekSerial += 1
        seekTarget = nil
        playhead.stop()
        item.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: nil)
        if isPlaying { go() }
        publishNowPlaying()
    }

    private func itemFailed(_ gen: Int) {
        guard gen == generation else { return }
        recover()
    }

    /// The store gave up on a stream (file changed, service refused, disk error).
    private func streamFailed(_ trackId: String) {
        guard !idle, !isLocalPlayback, item != nil || loadingStream, current?.id == trackId else { return }
        recover()
    }

    /// Forward audio buffered ahead of the playhead, in seconds.
    private var bufferedAhead: TimeInterval {
        guard let item, itemReady else { return 0 }
        let now = item.currentTime().seconds
        guard now.isFinite else { return 0 }
        var ahead = 0.0
        for value in item.loadedTimeRanges {
            let r = value.timeRangeValue
            let start = r.start.seconds, end = (r.start + r.duration).seconds
            if start.isFinite, end.isFinite, start <= now + 0.25, end > now {
                ahead = max(ahead, end - now)
            }
        }
        return ahead
    }

    /// The item ran out of data mid-play.
    private func itemStalled(_ gen: Int) {
        guard gen == generation, isPlaying else { return }
        if isLocalPlayback {
            beginStall(confirmed: false)
            go()
            return
        }
        let now = ContinuousClock.now
        // The notification comes in bursts.
        if let lastDry, now - lastDry < .seconds(1) { return }
        let again = lastDry.map { now - $0 < .seconds(20) } ?? false
        lastDry = now
        guard again else {
            // First time in a while. If data is already buffered (the reader block-switch
            // quirk), push immediately; otherwise let a small cushion accumulate first so
            // weak links don't stutter every few hundred milliseconds.
            beginStall(confirmed: false)
            if bufferedAhead >= 1.5 {
                go()
            } else {
                schedulePush(after: .seconds(2), generation: gen)
            }
            return
        }
        // Dry again right after a push: the link can't carry this quality.
        beginStall(confirmed: true)
        if let playing = currentQuality, quality.effective < playing {
            reload()
            return
        }
        // Nothing lower to switch to: let some buffer build up, then push again.
        schedulePush(after: .seconds(4), generation: gen)
    }

    private func schedulePush(after delay: Duration, generation gen: Int) {
        pushTask?.cancel()
        pushTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, gen == generation, isStalled else { return }
            go()
        }
    }

    private func updateBuffering() {
        let now: Bool
        if idle {
            now = false
        } else if let item {
            now = item.status == .unknown || (isPlaying && !isAdvancing)
        } else {
            // Resolving the asset, between retries, or waiting for a wave refill.
            now = true
        }
        guard now != buffering else { return }
        buffering = now
        if !now, seekTarget == nil { elapsed = position }
        // The lock screen extrapolates time from the rate: stop / re-anchor its clock.
        publishNowPlaying()
    }

    // MARK: Position and clock

    /// Live playback position. `elapsed` is the published copy of it.
    private var position: TimeInterval {
        if let seekTarget { return seekTarget }
        // An item that never got ready (still loading, or failed outright) has no time of its own.
        guard let item, itemReady else { return resumePosition }
        let t = item.currentTime().seconds
        guard t.isFinite else { return resumePosition }
        return max(0, duration > 0 ? min(t, duration) : t)
    }

    private func seekFinished(_ serial: Int) {
        guard serial == seekSerial else { return }
        seekTarget = nil
        // Landed somewhere unbuffered: don't let the player sit out its long wait there either.
        if isPlaying, !isAdvancing { go() }
        syncPlayhead()
        elapsed = position
        publishNowPlaying()
    }

    private func installClock() {
        clockInstalled = true
        guard timeObserver == nil else { return }
        timeObserver = avPlayer.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 2), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshElapsed() }
        }
        refreshElapsed()
    }

    private func removeClock() {
        clockInstalled = false
        guard let timeObserver else { return }
        avPlayer.removeTimeObserver(timeObserver)
        self.timeObserver = nil
    }

    private func refreshElapsed() {
        guard !idle, seekTarget == nil else { return }
        let t = position
        #if os(macOS)
        if duration - t <= 5 { prepareNextIfNeeded() }
        #endif
        if t != elapsed { elapsed = t }
        syncPlayhead()
    }

    /// Re-anchor the analyser's idea of the playhead (or say that it stands still).
    /// State changes and the foreground clock only; the audio thread extrapolates in between.
    private func syncPlayhead() {
        if itemReady, seekTarget == nil, let timebase = item?.timebase, timebase.effectiveRate == 1 {
            let now: CMTime = timebase.time
            playhead.run(from: now.seconds)
        } else {
            playhead.stop()
        }
    }

    /// The clock only matters while somebody can see it. In the background nothing in the
    /// app runs periodically; position is read on demand.
    private func observeAppLifecycle() {
        installClock()
        #if canImport(UIKit)
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.removeClock()
                if self?.isPlaying == false { self?.checkpointSession(persistFirst: true) }
            }
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.installClock() }
        }
        nc.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleWillTerminate() }
        }
        #elseif os(macOS)
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleWillTerminate() }
        }
        #endif
    }

    private func handleWillTerminate() {
        reportLeaving(finished: false)
        checkpointSession(persistFirst: true)
    }

    // MARK: Weak network

    /// Playback may use the network at all.
    private var networkUsable: Bool { network.isOnline && !settings.offlineMode }

    private var isStalled: Bool {
        isPlaying && (loadingStream || (item != nil && !isAdvancing))
    }

    /// Playback ran dry (`confirmed`) or is waiting for data. One stall = one report to the
    /// quality controller, sent once the wait has lasted; a long one gets a lower-quality item.
    private func beginStall(confirmed: Bool) {
        guard isPlaying else { return }
        if isLocalPlayback, !loadingStream {
            // Local/cached files should never stall; if CoreAudio or AVPlayer hangs, nudge
            // and then rebuild the item without reporting a network stall.
            guard item != nil, localStallTask == nil else { return }
            let gen = generation
            localStallTask = Task {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, gen == generation, isPlaying, item != nil, !isAdvancing else { return }
                activateSession()
                go()
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, gen == generation, isPlaying, item != nil, !isAdvancing else { return }
                localStallTask = nil
                reload()
            }
            return
        }
        guard loadingStream || item != nil else { return }
        if confirmed { reportStallOnce() }
        guard stallTask == nil else { return }
        let gen = generation
        armWatchdog()
        stallTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, gen == generation, isStalled else { return }
            // No route at all: nothing will arrive on this item. Park the track until there is one.
            guard networkUsable else { reload(); return }
            reportStallOnce()
            for _ in 0..<6 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, gen == generation, isStalled else { return }
                // Hardly anything of this track was heard, and the controller already asks for less:
                // there is no reason to keep waiting for the heavier file.
                if position < 5, let active = currentQuality ?? requestedQuality, quality.effective < active {
                    reload()
                    return
                }
            }
            stalledLong = true
            // The controller has stepped down by now (if it may): continue this track at that level.
            if let active = currentQuality ?? requestedQuality, quality.effective < active { reload() }
        }
    }

    /// An item can sit there ready, error-free and silent for ever. Half a minute without
    /// sound is treated as a failure — unless bytes are still actively arriving on a slow link.
    private func armWatchdog() {
        // Sound held for a while since it was armed: that shortage is over, this is a new one.
        if let soundSince, ContinuousClock.now - soundSince >= .seconds(10) {
            watchdog?.cancel()
            watchdog = nil
        }
        soundSince = nil
        guard watchdog == nil else { return }
        let gen = generation
        watchdog = Task {
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, gen == generation else { return }
            watchdog = nil
            guard isStalled else { return }
            // On a very slow mobile link already at the lowest quality, keep the item alive
            // as long as bytes are still flowing into `Transfer` instead of discarding it.
            if !loadingStream, item != nil, let track = current, store.isReceivingData(track.id) {
                if let playing = currentQuality, quality.effective < playing {
                    reload()
                } else {
                    if bufferedAhead >= 2.0 { go() }
                    armWatchdog()
                }
                return
            }
            recover()
        }
    }

    private func endStall() {
        stallTask?.cancel()
        stallTask = nil
        pushTask?.cancel()
        pushTask = nil
        localStallTask?.cancel()
        localStallTask = nil
        stallReported = false
        stalledLong = false
    }

    private func reportStallOnce() {
        // Running dry with no network says nothing about the link's speed.
        guard !stallReported, networkUsable else { return }
        stallReported = true
        quality.reportStall()
    }

    /// Drop the item but stay on the track, remembering where to pick up.
    private func suspendItem() {
        let at = position
        listened += max(0, at - segmentStart)
        generation += 1
        teardownItem()
        resumePosition = at
        segmentStart = at
        updateBuffering()
    }

    /// Rebuild the current track's item in place (lower quality, or a fresh connection).
    private func reload() {
        guard let track = current else { return }
        suspendItem()
        if !waitsForNetwork(track) { load(track) }
    }

    /// A stream can't be (re)built without a usable network: park the track with a notice and
    /// pick it up when the network is back. False when there is nothing to wait for.
    private func waitsForNetwork(_ track: Track) -> Bool {
        guard !networkUsable, !store.hasLocalCopy(track.id) else { return false }
        notice = Self.noticeWaiting
        whenOnline = .load(track, generation: generation)
        return true
    }

    /// The item died. Retry the same track from where it was; the store re-resolves expired URLs.
    private func recover() {
        guard let track = current else { finishQueue(); return }
        // The last attempt got somewhere, so this is a new incident with a fresh budget.
        if position - segmentStart > 10 { retries = 0 }
        suspendItem()
        scheduleRetry(for: track)
    }

    private func loadFailed(_ error: Error, track: Track) {
        // Nothing got attached, but a header fetch may have left its stall clock and retainer.
        teardownItem()
        if let e = error as? TrackStoreError, case .notAvailableOffline = e, session == nil {
            playDownloadedOrPark()
        } else {
            // Includes "not available offline" for a track that was already sounding:
            // that one waits for the network instead of being abandoned mid-way.
            scheduleRetry(for: track)
        }
    }

    private func scheduleRetry(for track: Track) {
        // Retrying can't work without a route; keep the attempts for when there is one.
        if waitsForNetwork(track) { return }
        let gen = generation
        guard retries < Self.backoff.count else {
            failures += 1
            if failures >= 4 {
                // Four tracks in a row failed: on a dead 1-bar mobile signal, park so playback
                // auto-resumes when the path changes instead of silently giving up forever.
                let wanted = isPlaying
                closeSession()
                generation += 1
                teardownItem()
                idle = true
                awaitingRefill = false
                failures = 0
                isPlaying = false
                resetPosition()
                notice = Self.noticeWaiting
                whenOnline = wanted ? .startTrack : nil
                updateBuffering()
                publishNowPlaying()
            } else {
                advance(autoplay: isPlaying)
            }
            return
        }
        let delay = Self.backoff[retries]
        retries += 1
        retryTask = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, gen == generation else { return }
            load(track)
        }
    }

    /// The current track isn't on disk and the network is off limits: play the next
    /// downloaded one, or park.
    private func playDownloadedOrPark() {
        var candidates = Array(queue.indices.dropFirst(index + 1))
        if repeatMode == .all, waveStationId == nil { candidates += queue.indices.prefix(index) }
        // `failures` bounds this if the store claims copies it then can't play.
        failures += 1
        if failures < 4, let local = candidates.first(where: { store.hasLocalCopy(queue[$0].id) }) {
            index = local
            notice = noticePlayingDownloaded
            start(autoplay: isPlaying)
        } else {
            parkOffline(resume: .startTrack)
        }
    }

    /// Nothing can play without the network: stay on the current track, paused, and pick up
    /// with `resume` when the network returns — if the user wanted sound.
    private func parkOffline(resume: Deferred) {
        let wanted = isPlaying
        closeSession()
        generation += 1
        teardownItem()
        idle = true
        awaitingRefill = false
        failures = 0
        isPlaying = false
        resetPosition()
        notice = noticeOffline
        whenOnline = wanted ? resume : nil
        updateBuffering()
        publishNowPlaying()
    }

    /// One long-lived observer of the network path and the offline switch; no polling.
    private func watchNetwork() {
        networkWatch = Task { [weak self] in
            while !Task.isCancelled {
                guard let network = self?.network, let settings = self?.settings else { return }
                self?.networkChanged()
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    withObservationTracking {
                        _ = network.generation
                        _ = settings.offlineMode
                    } onChange: { c.resume() }
                }
            }
        }
    }

    private func networkChanged() {
        guard networkUsable else { return }
        if notice != nil { notice = nil }
        flushPendingWaveFeedback()
        if let deferred = whenOnline {
            whenOnline = nil
            switch deferred {
            case .startTrack: start()
            case .advance: advance()
            case .wave(let station): playWave(station)
            case .load(let track, let gen): if gen == generation { load(track) }
            }
        } else if stalledLong, isStalled {
            // Stuck on a connection from the old path: start a new one.
            reload()
        }
    }

    // MARK: My Wave

    private func sendWaveFeedback(_ event: WaveFeedback, track: Track) {
        guard waveStationId != nil else { return }
        let position = current?.id == track.id ? index : queue.lastIndex { $0.id == track.id }
        guard let position, waveOrigins.indices.contains(position), let origin = waveOrigins[position] else { return }
        let report = WaveFeedbackReport(origin: origin, trackId: track.id,
                                        event: event, timestamp: Self.isoFormatter.string(from: Date()))
        pendingWaveFeedback.append(report)
        if pendingWaveFeedback.count > 50 { pendingWaveFeedback.removeFirst() }
        flushPendingWaveFeedback()
    }

    /// The outbox survives changes of playlist/station, but belongs to exactly one account.
    /// Always send in order, even when reconnecting as another track starts.
    private func flushPendingWaveFeedback() {
        guard feedbackTask == nil, !pendingWaveFeedback.isEmpty, networkUsable else { return }
        let svc = service
        feedbackTask = Task {
            defer { if !Task.isCancelled { feedbackTask = nil } }
            var retries = 0
            while !Task.isCancelled, networkUsable, let report = pendingWaveFeedback.first {
                do {
                    try await svc.waveFeedback(report)
                } catch where error.isNetworkFailure {
                    // A path change may already have fired while this request was in flight.
                    guard !Task.isCancelled, networkUsable, retries < Self.backoff.count else { return }
                    try? await Task.sleep(for: .seconds(Self.backoff[retries]))
                    retries += 1
                    continue
                } catch {
                    #if DEBUG
                    print("waveFeedback failed: \(error)")
                    #endif
                }
                guard !Task.isCancelled else { return }
                retries = 0
                // The in-flight item can have aged out of the bounded queue.
                if pendingWaveFeedback.first?.id == report.id { pendingWaveFeedback.removeFirst() }
            }
        }
    }

    /// Reports how the current track ended (finished vs. skipped) to the wave.
    /// Tracks that never got to sound are not reported.
    private func reportLeaving(finished: Bool) {
        guard waveStationId != nil, let track = session else { return }
        let played = currentPlayedSeconds
        if finished {
            sendWaveFeedback(.trackFinished(playedSeconds: played), track: track)
        } else {
            sendWaveFeedback(.skip(playedSeconds: played), track: track)
        }
    }

    private func refillIfNeeded() {
        guard let station = waveStationId, waveTask == nil, queue.count - index - 1 < 2,
              let origin = waveOrigins.reversed().lazy.compactMap({ $0 }).first else { return }
        guard networkUsable else {
            if awaitingRefill { parkOffline(resume: .advance) }
            return
        }
        let svc = service
        let ids = queue.suffix(100).map(\.id)
        waveTask = Task {
            guard !Task.isCancelled else { return }
            var offline = false
            do {
                let batch = try await svc.waveTracks(stationId: station, queue: ids, sessionId: origin.sessionId)
                guard !Task.isCancelled else { return }
                let known = Set(queue.map(\.id))
                let fresh = batch.tracks.filter { !known.contains($0.id) }
                let additions = fresh.isEmpty ? batch.tracks : fresh
                queue.append(contentsOf: additions)
                waveOrigins.append(contentsOf: repeatElement(batch.origin, count: additions.count))
            } catch {
                guard !Task.isCancelled else { return }
                offline = !networkUsable || error.isNetworkFailure
            }
            waveTask = nil
            if awaitingRefill {
                awaitingRefill = false
                if index + 1 < queue.count {
                    advance(autoplay: isPlaying)
                } else if offline {
                    parkOffline(resume: .advance)
                } else {
                    finishQueue()
                }
            } else {
                prefetchNext()
            }
        }
    }

    private func likeCurrent() {
        guard let track = current else { return }
        if let onLike {
            onLike(track)
        } else {
            notifyLikeChanged(track, liked: true)
            let svc = service
            Task { try? await svc.setLiked(true, track: track) }
        }
    }

    // MARK: Reporting and prefetch

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Total seconds actually heard in the active listen across seeks and reloads.
    private var currentPlayedSeconds: TimeInterval {
        guard session != nil else { return 0 }
        return listened + max(0, position - segmentStart)
    }

    private func reportFrom(stationId: String?) -> String {
        guard let station = stationId else { return "mobile-own-ymusic" }
        let sanitized = station
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: ",", with: "-")
        return "radio-mobile-\(sanitized)"
    }

    private func makePlayReport(track: Track, played: TimeInterval) -> PlayReport {
        let len = duration > 0 ? duration : Double(track.durationMs) / 1000
        return PlayReport(
            playId: sessionPlayId ?? UUID().uuidString.lowercased(),
            trackId: track.id,
            albumId: track.albumId,
            durationSeconds: max(0, len),
            playedSeconds: max(0, played),
            endPositionSeconds: max(0, position),
            fromCache: isLocalPlayback,
            timestamp: Self.isoFormatter.string(from: Date()),
            from: reportFrom(stationId: sessionStationId)
        )
    }

    private func emitPlayReport(_ report: PlayReport, persistFirst: Bool) {
        if let onReportPlay {
            onReportPlay(report, persistFirst)
        } else {
            let svc = service
            Task { try? await svc.reportPlay(report) }
        }
    }

    /// Flush an in-progress listen without closing it (paused in background, or app exit).
    /// Reuses `sessionPlayId` so a later final report updates/deduplicates the same listen.
    private func checkpointSession(persistFirst: Bool) {
        guard let track = session else { return }
        let played = currentPlayedSeconds
        guard played >= 10, played > lastCheckpointPlayed + 1 else { return }
        lastCheckpointPlayed = played
        emitPlayReport(makePlayReport(track: track, played: played), persistFirst: persistFirst)
    }

    /// The listen in progress is over (finished, skipped, replaced): tell the service if it
    /// was a real one. Must run while the old item is still attached.
    private func closeSession() {
        defer {
            listened = 0
            sessionPlayId = nil
            sessionStationId = nil
            lastCheckpointPlayed = 0
        }
        guard let track = session else { return }
        let played = currentPlayedSeconds
        session = nil
        guard played >= 10, played > lastCheckpointPlayed + 1 else { return }
        emitPlayReport(makePlayReport(track: track, played: played), persistFirst: false)
    }

    private var nextIndex: Int? {
        guard repeatMode != .one else { return nil }
        if queue.indices.contains(index + 1) { return index + 1 }
        if repeatMode == .all, waveStationId == nil, queue.count > 1 { return 0 }
        return nil
    }

    private func prefetchNext() {
        #if os(macOS)
        cancelPreparation()
        #endif
        guard session != nil, let nextIndex else { return }
        if networkUsable { store.prefetch(queue[nextIndex], quality: quality.effective) }
        #if os(macOS)
        prepareNextIfNeeded()
        #endif
    }

    #if os(macOS)
    private func applyFormat(_ format: MacAudioFormat?) {
        audioFormat = format
        guard let format else { return }
        currentBitrateKbps = format.bitrateKbps ?? currentBitrateKbps
        if format.codec == "FLAC" {
            currentQuality = .lossless
        } else if currentQuality == .lossless, ["AAC", "HE-AAC", "MP3"].contains(format.codec) {
            currentQuality = format.codec == "HE-AAC" ? .lq : .hq
        }
    }

    /// AVQueuePlayer drops the audio pipeline between items with processing taps.
    /// Instead, preroll one cached successor and start it on the outgoing item's
    /// host-clock boundary. The store's normal prefetch policy owns all network work.
    private func prepareNextIfNeeded() {
        guard settings.gaplessPlayback, session != nil, let nextIndex,
              let item, isPlaying, isAdvancing, seekTarget == nil,
              duration > 0, duration - position <= 5, duration - position > 0.4,
              prepared == nil, prepareTask == nil, isLocalPlayback || analysisURL != nil else { return }
        let track = queue[nextIndex]
        guard let playable = store.gaplessAsset(for: track.id, atLeast: networkUsable ? quality.effective : nil)
            else { return }
        let gen = generation
        prepareTask = Task { [weak self] in
            guard let audio = try? await playable.asset.loadTracks(withMediaType: .audio).first else { return }
            let format = await MacAudioFormat.read(audio)
            guard let self, !Task.isCancelled, self.generation == gen, self.nextIndex == nextIndex else { return }
            if let format, MacAudioRoute.shared.needsSwitch(to: format.sampleRate) { return }
            let source = SpectrumSource()
            let mix = self.spectrumMix(for: audio, track: track, source: source)
            let queued = self.makeItem(playable.asset, mix: mix)
            let standby = AVPlayer(playerItem: queued)
            standby.automaticallyWaitsToMinimizeStalling = false
            standby.allowsExternalPlayback = false
            standby.actionAtItemEnd = .pause
            standby.isMuted = self.avPlayer.isMuted
            // Preroll requires a ready player at rate zero. Bound setup time;
            // on a slow or unsupported file use the normal end-of-item path.
            for _ in 0..<50 {
                if standby.status != .unknown && queued.status != .unknown { break }
                try? await Task.sleep(for: .milliseconds(20))
                if Task.isCancelled { return }
            }
            // Hold the opening spectrum across preroll, until the visible view
            // can switch from the outgoing source to this one.
            if self.spectrumSource.isWatched { source.beginWatching() }
            guard standby.status == .readyToPlay, queued.status == .readyToPlay,
                  !Task.isCancelled, await standby.preroll(atRate: 1),
                  !Task.isCancelled, self.generation == gen, self.nextIndex == nextIndex,
                  self.settings.gaplessPlayback, self.isPlaying, self.isAdvancing,
                  let timebase = item.timebase else { return }
            let clock = CMClock.hostTimeClock
            let start = timebase.convertTime(item.duration, to: clock)
            guard (0.25...5.5).contains((start - clock.time).seconds) else { return }
            standby.volume = self.avPlayer.volume
            self.prepared = PreparedItem(index: nextIndex, track: track, playable: playable,
                                         format: format, source: source, player: standby, item: queued, start: start)
            standby.setRate(1, time: .invalid, atHostTime: start)
        }
    }

    private func cancelPreparation() {
        prepareTask?.cancel()
        prepareTask = nil
        prepared?.player.pause()
        prepared?.player.replaceCurrentItem(with: nil)
        prepared?.source.endWatching()
        prepared = nil
    }

    /// The next player already owns a running clock. Move the observers, reporting
    /// and visualizer to that clock, without seeking or restarting its output.
    private func promotePreparedItem() -> Bool {
        guard let next = prepared, next.player.status == .readyToPlay,
              next.item.status == .readyToPlay, isPlaying else { return false }
        prepared = nil
        reportLeaving(finished: true)
        closeSession()
        generation += 1
        teardownItem()
        index = next.index
        retries = 0
        resetPosition()
        duration = Double(next.track.durationMs) / 1000
        next.source.endWatching()
        spectrumSource = next.source
        adopt(next.playable)
        applyFormat(next.format)
        item = next.item
        replacePlayer(next.player)
        observe(next.item, generation: generation)
        itemStatusChanged(generation)
        publishNowPlaying()
        return true
    }

    func refreshAudioPreferences() {
        prefetchNext()
    }
    #endif

    // MARK: Spectrum

    /// Audio mix that feeds the wave backdrop, or `nil` (no audio track, tap refused): then
    /// the track just plays without it.
    private func spectrumMix(for audio: AVAssetTrack, track: Track, source: SpectrumSource) -> AVAudioMix? {
        #if os(macOS)
        return SpectrumTap.audioMix(for: audio, publishingTo: source, dsp: MacDSP.shared.makeProcessor(track: track))
        #else
        return SpectrumTap.audioMix(for: audio, publishingTo: source)
        #endif
    }

    // MARK: System integration

    /// State changes only; the system keeps time by itself in between.
    private func publishNowPlaying() {
        #if CARPLAY
        nowPlaying.useWaveArtwork = WaveTuning.isMyWave(waveStationId) && settings.waveMotion != .still
        #endif
        nowPlaying.update(track: current, elapsed: position, duration: duration,
                          playing: isPlaying && !buffering)
    }

    private func installRemoteCommands() {
        nowPlaying.install(.init(
            play: { [weak self] in if self?.isPlaying == false { self?.togglePlay() } },
            pause: { [weak self] in self?.pause() },
            toggle: { [weak self] in self?.togglePlay() },
            next: { [weak self] in self?.next() },
            previous: { [weak self] in self?.previous() },
            seek: { [weak self] t in self?.seek(to: t) },
            like: { [weak self] in self?.likeCurrent() },
            dislike: { [weak self] in self?.dislikeCurrent() }))
    }

    private func activateSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }

    private func observeSession() {
        #if os(iOS)
        let nc = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: nil) { [weak self] n in
            let type = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let opts = n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            Task { @MainActor [weak self] in self?.handleInterruption(type, opts) }
        }
        nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: nil) { [weak self] n in
            let reason = n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in self?.handleRouteChange(reason) }
        }
        nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
                self?.recreatePlayer()
            }
        }
        #elseif os(macOS)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.service.resetConnections()
                self?.scheduleMacAudioRecovery(recreate: false)
            }
        }
        var outputAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &outputAddr, DispatchQueue.main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.scheduleMacAudioRecovery(recreate: false) }
        }
        var restartAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyServiceRestarted,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &restartAddr, DispatchQueue.main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.scheduleMacAudioRecovery(recreate: true) }
        }
        #endif
    }

    #if os(macOS)
    /// Re-bind `AVPlayerItem` (and its `MTAudioProcessingTap`) after a macOS output device switch
    /// or wake from sleep, or recreate `AVPlayer` if `coreaudiod` restarted.
    private func scheduleMacAudioRecovery(recreate: Bool) {
        cancelPreparation()
        routeRecoveryTask?.cancel()
        routeRecoveryTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            routeRecoveryTask = nil
            if recreate || avPlayer.status == .failed {
                recreatePlayer()
                return
            }
            guard !idle, item != nil else { return }
            if isPlaying {
                reload()
            } else {
                needsMacRebind = true
            }
        }
    }
    #endif

    #if os(iOS)
    private func handleInterruption(_ typeRaw: UInt?, _ optionsRaw: UInt?) {
        guard let typeRaw, let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        switch type {
        case .began:
            resumeAfterInterruption = isPlaying
            if isPlaying { pause() }
        case .ended:
            let opts = AVAudioSession.InterruptionOptions(rawValue: optionsRaw ?? 0)
            if resumeAfterInterruption && opts.contains(.shouldResume) { resume() }
            resumeAfterInterruption = false
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ reasonRaw: UInt?) {
        guard let reasonRaw, let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else { return }
        // Headphones unplugged / Bluetooth gone: don't blast the speaker.
        if reason == .oldDeviceUnavailable && isPlaying { pause() }
    }
    #endif
}
