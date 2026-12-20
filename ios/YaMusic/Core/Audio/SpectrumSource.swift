import Foundation
import os

/// What the analyser knows about one instant of the music. Everything except `tempoHz` and `pulseHz` is 0...1.
nonisolated struct SpectrumFrame: Sendable, Equatable {
    /// Loudness-aware band energies: x = bass (30–200), y = low-mid (200–900),
    /// z = high-mid (900–3200), w = treble (3200–12000).
    var bands = SIMD4<Float>.zero
    /// A hit in the low end (kick, 808, bass attack): a short envelope whose peak is the hit's strength,
    /// i.e. how prominent the hit is among the main low hits of the passage it is in.
    var kick: Float = 0
    /// A hit in the mids (snare, clap, stab, riff note), not counting what a kick itself puts there.
    var snare: Float = 0
    /// The same two hits as events: the hit's strength on the one analysis step where its light starts, 0 on
    /// every other. `SpectrumSource.frame(at:)` shows a hit for a few display frames, with its time; a reader
    /// starts one light per hit time. `kick` / `snare` above are envelopes of these for anything that wants a pulse.
    var lowHit: Float = 0
    var midHit: Float = 0
    /// Media time of the step `lowHit` / `midHit` is on (set by `SpectrumSource.frame(at:)`). A reader starts one
    /// light per hit by remembering the last time it saw, so two readers, or one reading the same moment twice,
    /// each get every hit once.
    var lowHitAt: Double = 0
    var midHitAt: Double = 0
    /// High-end onset (hi-hats, sizzle, cymbals).
    var snap: Float = 0
    /// Macro loudness against the track's recent ceiling: calm in intros/breakdowns, 1 in drops.
    var level: Float = 0
    /// Buildup / spectral brightness / storm charge.
    var tension: Float = 0
    /// How heavy the low end is right now: the sub-bass alone (28–110 Hz) against the loudest the track has
    /// been lately. 0 = thin low end (a light kick, a bass guitar), 1 = a sub or an 808 that carries the mix.
    /// Follows the sound itself, held notes included, not only attacks.
    var heft: Float = 0
    /// Persistent, spectrally concentrated mids (sung notes and instruments alike).
    var sustainedTone: Float = 0
    /// First heavy bass attack accompanying a section-level increase in loudness.
    var drop: Float = 0
    /// Estimated beat rate in Hz (e.g. 2.0 = 120 BPM, 2.83 = 170 BPM). 0 until the first estimate; afterwards
    /// the last estimate is kept through breaks (`beatConfidence` says how much it is worth).
    var tempoHz: Float = 0
    /// The beat rate folded into one octave and eased over seconds (Hz): no octave jumps, no steps while the
    /// analyser runs. Meant for scaling motion. 2.0 (120 BPM) until the first tempo estimate, and again after
    /// every restart of the analyser (seek, new track): ease it on the reader's side across those.
    var pulseHz: Float = 2.0
    /// How rhythmic / beat-locked the track currently is (0...1).
    var beatConfidence: Float = 0
    /// Continuous phase within the beat (0...1; 0 = right on the beat).
    var beatPhase: Float = 0

    static let zero = SpectrumFrame()
}

/// Thread-safe timeline between the audio analyser and whatever draws it.
///
/// An audio tap sees samples well before they are heard (about half a second with `AVPlayer`,
/// in buffers of up to a few thousand frames), so the analyser stamps every result with the
/// exact media time it belongs to and the renderer asks for "what is sounding now" from its own
/// display link. That keeps the picture locked to the beat however the tap chops the stream.
///
/// Deliberately *not* observable: publishing band energies through SwiftUI observation
/// re-rendered views at the audio rate.
///
/// The analyser only does its FFT while somebody is watching (`isWatched`), so audio in the
/// background / on the lock screen costs nothing extra.
nonisolated final class SpectrumSource: @unchecked Sendable {
    /// Where the playhead is. The player keeps it current.
    let clock = PlayheadClock()

    /// ~86 results a second: room for several seconds of tap lead.
    private static let capacity = 512
    /// A result older than this says nothing about the present (stall, analyser gone).
    private static let stale = 0.25
    /// Onsets are short impulses: a reader running slower than the analysis rate (e.g. 30 Hz on iOS)
    /// takes the peak impulse since its last read, looking back this far at most.
    private static let onsetWindow = 0.055
    /// Cover a full 15 fps frame while staying below the shortest kick roll interval.
    private static let lowHitWindow = 0.070

    private struct State {
        var frames = [SpectrumFrame](repeating: .zero, count: SpectrumSource.capacity)
        var times = [Double](repeating: 0, count: SpectrumSource.capacity)
        var head = 0
        var count = 0
        var lastRead = -Double.infinity
        var watchers = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// What is being heard right now (`lead` seconds from now, to cover the display's own
    /// frame presentation time). Zero while playback is paused, stalled or not analysed.
    func snapshot(lead: Double = 0) -> SpectrumFrame {
        guard let now = clock.now else { return .zero }
        return frame(at: now + lead)
    }

    /// The newest result at or before `mediaTime`; its transient impulses are the strongest since the last read.
    func frame(at mediaTime: Double) -> SpectrumFrame {
        state.withLock { s in
            var out = SpectrumFrame.zero
            var found = false
            var k = s.count - 1
            while k >= 0 {
                let i = (s.head + k) % Self.capacity
                let t = s.times[i]
                k -= 1
                if t > mediaTime { continue }
                if !found {
                    guard mediaTime - t < Self.stale else { break }
                    out = s.frames[i]
                    out.lowHitAt = t
                    out.midHitAt = t
                    found = true
                    continue
                }
                if mediaTime - t > Self.lowHitWindow { break }
                // The newest hit of the last moments, whoever has read it before (hits are further apart
                // than this window, so there is one at most).
                if out.lowHit <= 0, s.frames[i].lowHit > 0 { out.lowHit = s.frames[i].lowHit; out.lowHitAt = t }
                if mediaTime - t > Self.onsetWindow { continue }
                if out.midHit <= 0, s.frames[i].midHit > 0 { out.midHit = s.frames[i].midHit; out.midHitAt = t }
                if t <= s.lastRead { continue }
                out.kick = max(out.kick, s.frames[i].kick)
                out.snare = max(out.snare, s.frames[i].snare)
                out.snap = max(out.snap, s.frames[i].snap)
                out.drop = max(out.drop, s.frames[i].drop)
            }
            s.lastRead = mediaTime
            return out
        }
    }

    /// Called by the analyser (audio thread): `frame` describes the audio at `mediaTime`.
    func append(_ frame: SpectrumFrame, at mediaTime: Double) {
        state.withLock { s in
            if s.count == Self.capacity {
                s.head = (s.head + 1) % Self.capacity
                s.count -= 1
            }
            let i = (s.head + s.count) % Self.capacity
            s.frames[i] = frame
            s.times[i] = mediaTime
            s.count += 1
        }
    }

    /// Media time jumped (seek, new item): what is queued belongs to another place.
    func discard() {
        state.withLock { $0.count = 0; $0.head = 0; $0.lastRead = -.infinity }
    }

    /// True while at least one visualiser is on screen. Producers should skip their work otherwise.
    var isWatched: Bool { state.withLock { $0.watchers > 0 } }

    /// A visualiser came on screen. Balance with `endWatching()`.
    func beginWatching() { state.withLock { $0.watchers += 1 } }
    func endWatching() { state.withLock { $0.watchers = max(0, $0.watchers - 1) } }
}
