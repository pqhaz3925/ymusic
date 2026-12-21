import Accelerate
import CoreAudio
import Foundation
import Synchronization

/// Musical FFT analyser, event picker and tempo tracker behind the wave backdrop.
///
/// Every quarter window (~11.6 ms at 44.1 kHz):
///   1. Hann window -> real FFT -> 4 loudness-aware perceptual bands + macro loudness & buildup tension.
///   2. 16 narrow log-spaced bands. For each, how far its loudness-compressed energy rose above what it held
///      ~45 ms ago, as a share of the band's own recent ceiling. Averaged over the 6 low bands this is the
///      onset function of the low channel (kick, 808, bass attack), over 7 bands from 310 Hz to 4.2 kHz the
///      one of the mid channel (snare, clap, stab, riff note). Band by band, so a kick over a bass that never
///      lets go still registers; compressed, so the size of the rise says how hard the hit is.
///   3. Events. A hit is a rise of its channel's onset function; its light starts where the rise reaches
///      0.7 of its peak, its size is the peak. The tempo grid has no say in it. Except for distinct bass
///      reattacks in a roll, two hits of one channel closer than `minGap` share one light and the
///      stronger one gets it: the picker runs `lookSeconds` behind the newest analysis, so it sees the stronger
///      hit coming (the tap is ~0.5 s ahead of the playhead; the delay is invisible). The channels do not
///      share a gap. What a low hit itself brings into the mid bands (the kick's click) is learned from the
///      low hits and taken out of the mid channel, so a kick alone gives no mid light and a clap right
///      after a kick still gets its own.
///   4. Strength = the hit's size against the main hits of the passage it is in (a reference that follows
///      the recent main hits and lets go after a second without one). Main hits are at full strength
///      however loud or busy the passage; lesser hits get proportionally less.
///   5. Density: main hits keep their strength up to `strongRate` a second; lesser hits and the mid channel
///      are scaled together by what the main hits leave under `roomRate`. Slow meters, no thresholds: the
///      same sound gets the same answer in every bar.
///   6. `drop`: a step in loudness arms the next strong hit with a substantial sub-bass tail.
///   7. Tempo: autocorrelation of the onset signal scored with a comb over 1 to 4 periods (so 4/3 and 2/3
///      of the tempo, which miss a tooth, lose), with hysteresis; held through breaks. Used
///      for decay times and the gentle sway only. `pulseHz` is the same rate folded into one octave and
///      eased, for scaling motion.
///
/// `process` runs on the tap's real-time thread: zero heap allocations, no locks of its own.
nonisolated final class SpectrumAnalyzer: @unchecked Sendable {
    private static let maxLog2n = 13
    private static let maxN = 1 << maxLog2n

    /// Perceptual band edges in Hz: bass, low-mid (vocals/chords), high-mid (presence/lead), treble.
    private static let bandLow = SIMD4<Float>(30, 200, 900, 3200)
    private static let bandHigh = SIMD4<Float>(200, 900, 3200, 12000)
    private static let loudRange: (Float, Float) = (30, 10000)
    private static let loudFloor: Float = 0.018

    /// 16 narrow log-spaced bands for spectral flux: 6 low (35–220), 7 mid (220–2600), 3 high (2600–10000).
    private static let fluxEdges: [Float] = [
        35, 55, 78, 105, 138, 175, 220,
        310, 440, 620, 880, 1250, 1800, 2600,
        4200, 6600, 10000
    ]
    private static let fluxBands = 16
    private static let lowBands = 6
    private static let midEndBand = 13

    /// Low channel = flux bands 0..<6 (35–220 Hz); mid channel = bands 7..<14 (310 Hz – 4.2 kHz).
    private static let midFirstBand = 7
    private static let midBandCount = 7
    /// Loudness exponent: a band's energy is compared as energy^0.3, so the size of a rise is roughly how
    /// much louder the band got, and a hit 10 dB weaker in a band counts half.
    private static let compress: Float = 0.3

    /// Tempo tracker: ~15 s of onset history (stored twice in a row so any stretch of it is contiguous),
    /// candidate beat lags up to 112 hops and their autocorrelation up to 4 beats.
    private static let ossCapacity = 1280
    private static let maxLagCap = 112
    private static let acCapacity = 4 * maxLagCap + 8
    /// Ring of analysed hops the event picker works in.
    private static let ringCount = 32
    /// How far behind the newest analysis events are decided (seconds): long enough to see the stronger of
    /// two hits `minGap` apart before either gets its light.
    private static let lookSeconds: Float = 0.116
    /// A low rise with no attack in the mid bands is taken at this share of its size ...
    private static let drumless: Float = lab(6, 0.75)
    /// ... between these shares of the passage's own kick click it is blended up to its full size.
    private static let drumRange = SIMD2<Float>(lab(7, 0.10), lab(8, 0.35))
    /// Crowding (more main low hits asked for than `strongRate` a second): fully on from this multiple of it;
    /// the low curve's toe and knee are then multiplied by `crowdStretch`, a low rise without attack is taken
    /// at `crowdDrumless` of its size, and the attack reference follows the stronger attacks (`crowdTurn` = 1)
    /// instead of the weaker ones.
    private static let crowdFull: Float = lab(11, 1.6)
    private static let crowdStretch: Float = lab(9, 1.0)
    private static let crowdDrumless: Float = lab(10, 0.75)
    private static let crowdTurn: Float = lab(12, 0)
    /// A mid hit this close after a big light is the same sound.
    private static let fuseSeconds: Float = 0.060
    /// Normal separation, with a shorter floor for kicks that recede and strike again.
    private static let minGap: Float = 0.095
    private static let rollGap: Float = 0.075
    /// A hit's rise is over within this long: its size is the largest value of the onset function in it.
    private static let riseSpan: Float = 0.070
    /// Fast level history for the section-change detector (~4.4 s at 86 hops/s, stored twice in a row).
    private static let levelCapacity = 384

    // Event picking and strength.
    private static let onsetFloor: Float = 0.045     // smallest rise that can be a hit, also above 0.6 x the slow mean
    private static let minStrength: Float = 0.10     // a light weaker than this is not sent: it could not be seen, and it would take a slot
    // Low channel: the same kick measures 0.7...1.3 of its typical size depending on the bass under it, and
    // all of those must come out as full. So its reference sits in the lower half of the main hits (down
    // faster than up) and a hit is full from 0.7 of it. Mid channel:
    // the same; with a knee of 0.9 the same stab came out anywhere between 0.5 and 1 from bar to bar.
    // Under the knee the strength falls as a power of the size (`steep`): a lesser hit is modest, a faint
    // one fades out, and there is no threshold for a repeating sound to sit on.
    private static let lowToe: Float = lab(0, 0.42)
    private static let lowKnee: Float = lab(1, 0.65)
    private static let lowSteep: Float = lab(2, 1.5)
    private static let midToe: Float = lab(3, 0.50)
    private static let midKnee: Float = lab(4, 0.80)
    private static let midSteep: Float = lab(5, 1.5)
    private static let referenceFloor: Float = 0.10  // the passage reference never falls below this rise
    private static let mainShare: Float = 0.60       // hits at least this large (against the reference) are its "main hits"
    private static let referenceHold: Float = 1.0    // seconds without a main hit before the reference lets go
    private static let referenceRelease: Float = 2.5 // ... and its time constant then
    // Density. `strongRate`: main hits per second above which they are scaled down together ("about 3.3
    // strong lights a second" was too aggressive). `roomRate`: lesser hits and the mid channel share what the
    // main hits leave under it, all by the same factor, never less than `leastShare`. The meters behind
    // both are slow (two stages of `meterTime`), so the same sound gets the same answer bar after bar.
    private static let strongRate: Float = 3.3
    private static let roomRate: Float = 3.3
    private static let leastShare: Float = 0.25
    private static let meterTime: Float = 1.5
    // Section change ("global wave").
    private static let dropWindow: Float = 2.5       // the level must top everything heard in this many seconds ...
    private static let dropExclude: Float = 0.35     // ... not counting the step itself ...
    private static let dropStepDb: Float = 4.0       // ... by this much

    private static let layoutFloat32: UInt64 = 1
    private static let layoutInt16: UInt64 = 2

    private struct RawHop {
        var time: Double = 0
        var bands = SIMD4<Float>.zero
        var level: Float = 0
        var tension: Float = 0
        var heft: Float = 0
        var tone: Float = 0
        /// Onset functions of the two channels: mean compressed rise of the channel's bands (0...1).
        var low: Float = 0
        var mid: Float = 0
        /// Plain energy of each channel's bands (which of two close rises is the big one).
        var lowEnergy: Float = 0
        /// Attack region of the kick (78–220 Hz), above its sustained sub.
        var upperBass: Float = 0
        var midEnergy: Float = 0
        var highFlux: Float = 0
        /// Fast broadband level, dB.
        var levelDb: Float = -120
        var tempoHz: Float = 0
        var pulseHz: Float = 0
        var beatConf: Float = 0
        var beatPhase: Float = 0
        var armed = false
    }

    /// The size of a passage's main hits in one channel: follows them up and down, lets go once they stop.
    /// A hit's strength is its size against this.
    nonisolated private struct PassageReference {
        /// Nothing under `toe` of the reference, full strength from `knee` of it; between them
        /// strength = ((size - toe) / (knee - toe))^steep.
        let toe: Float
        let knee: Float
        let steep: Float
        /// How fast the reference moves to a main hit above / below it.
        let up: Float
        let down: Float
        var level: Float = 0
        var sinceMain: Float = 0

        mutating func tick(_ dt: Float) {
            sinceMain += dt
            if level > 0, sinceMain > SpectrumAnalyzer.referenceHold {
                level = max(level * expf(-dt / SpectrumAnalyzer.referenceRelease), SpectrumAnalyzer.referenceFloor)
            }
        }

        /// The strength a hit of size `rise` would get, without taking it.
        /// `stretch` moves the toe and the knee up together (1 = as they are).
        func peek(_ rise: Float, stretch: Float = 1) -> Float {
            let ref = level > 0 ? level : max(rise, SpectrumAnalyzer.referenceFloor)
            return shaped(rise / (max(ref, SpectrumAnalyzer.referenceFloor) * stretch))
        }

        private func shaped(_ x: Float) -> Float {
            powf(min(max((x - toe) / (knee - toe), 0), 1), steep)
        }

        /// Takes a hit of size `rise`; returns its strength (0...1).
        mutating func take(_ rise: Float, stretch: Float = 1) -> Float {
            if level <= 0 {
                level = max(rise, SpectrumAnalyzer.referenceFloor)
                sinceMain = 0
            } else if rise >= SpectrumAnalyzer.mainShare * level {
                // A jump (a new, louder passage) is followed at once.
                level += (rise - level) * (rise > 1.5 * level ? 0.5 : (rise > level ? up : down))
                sinceMain = 0
            }
            return shaped(rise / (max(level, SpectrumAnalyzer.referenceFloor) * stretch))
        }
    }

    private let source: SpectrumSource
    private let setup: FFTSetup

    // Preallocated DSP buffers (audio-thread owned after init).
    private let windows = UnsafeMutablePointer<Float>.allocate(capacity: 2048 + 4096 + 8192)
    private let history = UnsafeMutablePointer<Float>.allocate(capacity: maxN)
    private let frame = UnsafeMutablePointer<Float>.allocate(capacity: maxN)
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: maxN)
    private let re = UnsafeMutablePointer<Float>.allocate(capacity: maxN / 2)
    private let im = UnsafeMutablePointer<Float>.allocate(capacity: maxN / 2)
    private let mags = UnsafeMutablePointer<Float>.allocate(capacity: maxN / 2)

    private let fluxEdge = UnsafeMutablePointer<Float>.allocate(capacity: fluxBands + 1)
    private let fluxCeiling = UnsafeMutablePointer<Float>.allocate(capacity: fluxBands)
    private let fluxReference = UnsafeMutablePointer<Float>.allocate(capacity: fluxBands)
    private let fluxRecent = UnsafeMutablePointer<Float>.allocate(capacity: fluxBands * 4)

    // Tempo & phase tracker buffers (zero allocation).
    private let oss = UnsafeMutablePointer<Float>.allocate(capacity: ossCapacity * 2)
    private let tempoScore = UnsafeMutablePointer<Float>.allocate(capacity: maxLagCap)
    private let autocorr = UnsafeMutablePointer<Float>.allocate(capacity: acCapacity)
    private let ring = UnsafeMutablePointer<RawHop>.allocate(capacity: ringCount)
    private let levelHistory = UnsafeMutablePointer<Float>.allocate(capacity: levelCapacity * 2)

    /// Source format packed atomically:
    /// bits 0-1 layout (0 = unsupported), bit 2 interleaved, bits 8-15 channels, bits 32-63 sample rate.
    private let format = Atomic<UInt64>(0)

    // Audio-thread state.
    private var n = 0
    private var pending = 0
    private var warmup = 0
    private var lastEnd = -Double.infinity

    private var bandPeak = SIMD4<Float>(repeating: 0.025)
    private var loudPeak: Float = SpectrumAnalyzer.loudFloor
    private var fastLevel: Float = 0
    private var medLevel: Float = 0
    private var valleyLevel: Float = 0
    private var tensionSmooth: Float = 0
    private var fastPower: Float = 0

    // Slow means of the onset functions (a hit must stand out of them).
    private var lowBase: Float = 0
    private var midBase: Float = 0
    private var highBase: Float = 0
    private var percMean: Float = 0

    // Tempo & PLL state.
    private var ossHead = 0
    private var ossFilled = 0
    private var tempoTick = 0
    private var estPeriod: Float = 0        // hops per beat
    private var candidateLag = 0
    private var candidateStreak = 0
    private var beatConfidence: Float = 0
    private var beatPhase: Float = 0        // 0...1, 0 = on beat
    private var pulseLog: Float = 1         // log2 of the pulse rate in Hz (1 = 120 BPM)
    private var pulseTargetLog: Float = 1

    // Event picker state.
    private var hopCount = 0
    private var sinceLow: Float = 1
    /// Strength (before the density control) of the last big light.
    private var lastBig: Float = 0
    /// The mid-band attack that the passage's main low hits come with (their weaker ones); < 0 = not known yet.
    private var clickLevel: Float = -1
    private var sinceMid: Float = 1
    private var sinceSnap: Float = 1
    private var sinceDrop: Float = 10
    private var lowReference = PassageReference(toe: lowToe, knee: lowKnee, steep: lowSteep, up: 0.10, down: 0.25)
    private var midReference = PassageReference(toe: midToe, knee: midKnee, steep: midSteep, up: 0.10, down: 0.25)
    /// What the music asks for, in light strength per second (two-stage meters, before any dimming):
    /// main hits, and everything else.
    private var mainDemand = SIMD2<Float>.zero
    private var otherDemand = SIMD2<Float>.zero
    /// What the low hits would ask for as main lights with the curve where it stands (before `crowding` acts).
    private var rawDemand = SIMD2<Float>.zero
    private var levelHead = 0
    private var levelFilled = 0
    private var dropOpen: Float = 0
    private var kickEnv: Float = 0
    private var snareEnv: Float = 0
    private var snapEnv: Float = 0
    private var dropEnv: Float = 0

    init(source: SpectrumSource) {
        self.source = source
        setup = vDSP_create_fftsetup(vDSP_Length(Self.maxLog2n), FFTRadix(kFFTRadix2))!
        var at = 0
        for size in [2048, 4096, 8192] {
            vDSP_hann_window(windows + at, vDSP_Length(size), Int32(vDSP_HANN_NORM))
            at += size
        }
        for i in 0...Self.fluxBands { (fluxEdge + i).initialize(to: Self.fluxEdges[i]) }
        fluxCeiling.initialize(repeating: 0, count: Self.fluxBands)
        fluxReference.initialize(repeating: 0, count: Self.fluxBands)
        fluxRecent.initialize(repeating: 0, count: Self.fluxBands * 4)
        history.initialize(repeating: 0, count: Self.maxN)
        frame.initialize(repeating: 0, count: Self.maxN)
        scratch.initialize(repeating: 0, count: Self.maxN)
        re.initialize(repeating: 0, count: Self.maxN / 2)
        im.initialize(repeating: 0, count: Self.maxN / 2)
        mags.initialize(repeating: 0, count: Self.maxN / 2)
        oss.initialize(repeating: 0, count: Self.ossCapacity * 2)
        tempoScore.initialize(repeating: 0, count: Self.maxLagCap)
        autocorr.initialize(repeating: 0, count: Self.acCapacity)
        ring.initialize(repeating: RawHop(), count: Self.ringCount)
        levelHistory.initialize(repeating: -120, count: Self.levelCapacity * 2)
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
        windows.deallocate(); history.deallocate(); frame.deallocate(); scratch.deallocate()
        re.deallocate(); im.deallocate(); mags.deallocate()
        fluxEdge.deallocate(); fluxCeiling.deallocate(); fluxReference.deallocate(); fluxRecent.deallocate()
        oss.deallocate(); tempoScore.deallocate(); autocorr.deallocate(); ring.deallocate(); levelHistory.deallocate()
    }

    func configure(_ asbd: AudioStreamBasicDescription) {
        let flags = asbd.mFormatFlags
        let channels = Int(asbd.mChannelsPerFrame)
        let interleaved = flags & kAudioFormatFlagIsNonInterleaved == 0
        let samplesPerFrame = interleaved ? channels : 1
        var layout: UInt64 = 0
        if asbd.mFormatID == kAudioFormatLinearPCM, flags & kAudioFormatFlagIsBigEndian == 0,
           (1...255).contains(channels), asbd.mSampleRate >= 8000, asbd.mSampleRate <= 768_000 {
            let isFloat = flags & kAudioFormatFlagIsFloat != 0
            if isFloat, asbd.mBitsPerChannel == 32, Int(asbd.mBytesPerFrame) == 4 * samplesPerFrame {
                layout = Self.layoutFloat32
            } else if !isFloat, flags & kAudioFormatFlagIsSignedInteger != 0,
                      asbd.mBitsPerChannel == 16, Int(asbd.mBytesPerFrame) == 2 * samplesPerFrame {
                layout = Self.layoutInt16
            }
        }
        guard layout != 0 else { format.store(0, ordering: .relaxed); return }
        let packed = layout | (interleaved ? 4 : 0) | UInt64(channels) << 8
            | UInt64(asbd.mSampleRate.rounded()) << 32
        format.store(packed, ordering: .relaxed)
    }

    func reset() { format.store(0, ordering: .relaxed) }

    func process(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int,
                 mediaStart: Double, mediaDuration: Double) {
        guard frames > 0, source.isWatched else { lastEnd = -.infinity; return }
        let packed = format.load(ordering: .relaxed)
        let layout = packed & 3
        guard layout != 0 else { return }
        let interleaved = packed & 4 != 0
        let channels = Int((packed >> 8) & 0xFF)
        let sampleRate = Float(packed >> 32)
        let width = layout == Self.layoutFloat32 ? 4 : 2
        let size = sampleRate <= 50_000 ? 2048 : sampleRate <= 100_000 ? 4096 : 8192

        let timed = mediaStart.isFinite && mediaDuration.isFinite
        let continuous = timed ? abs(mediaStart - lastEnd) < 0.1 : lastEnd.isNaN
        if !continuous || size != n { restart(size: size) }
        lastEnd = timed ? mediaStart + mediaDuration : .nan

        let buffers = UnsafeMutableAudioBufferListPointer(list)
        guard buffers.count >= 1, let first = buffers[0].mData else { return }
        let stride = interleaved ? channels : 1
        guard Int(buffers[0].mDataByteSize) >= frames * stride * width else { return }
        let left = UnsafeRawPointer(first)
        var right: UnsafeRawPointer?
        if interleaved {
            if channels >= 2 { right = left + width }
        } else if buffers.count >= 2, let second = buffers[1].mData,
                  Int(buffers[1].mDataByteSize) >= frames * width {
            right = UnsafeRawPointer(second)
        }

        let hop = n / 4
        let hopSeconds = Float(hop) / sampleRate
        let windowHalfSec = Double(n / 2) / Double(sampleRate)
        var offset = 0
        while offset < frames {
            let piece = min(frames - offset, hop - pending)
            let at = offset * stride * width
            ingest(left + at, right.map { $0 + at }, count: piece, stride: stride, float32: layout == Self.layoutFloat32)
            offset += piece
            pending += piece
            guard pending == hop else { break }
            pending = 0
            let windowEndTime = timed ? mediaStart + Double(offset) / Double(sampleRate) : (source.clock.now ?? .nan)
            guard windowEndTime.isFinite else { continue }
            // Stamp each hop at the exact centre of its Hann window.
            let raw = analyzeHop(sampleRate: sampleRate, dt: hopSeconds, centerTime: windowEndTime - windowHalfSec)
            pushAndEmit(raw, dt: hopSeconds)
        }
    }

    private func restart(size: Int) {
        n = size
        pending = 0
        warmup = 0
        history.update(repeating: 0, count: Self.maxN)
        fluxCeiling.update(repeating: 0, count: Self.fluxBands)
        fluxReference.update(repeating: 0, count: Self.fluxBands)
        fluxRecent.update(repeating: 0, count: Self.fluxBands * 4)
        oss.update(repeating: 0, count: Self.ossCapacity * 2)
        tempoScore.update(repeating: 0, count: Self.maxLagCap)
        autocorr.update(repeating: 0, count: Self.acCapacity)
        ring.update(repeating: RawHop(), count: Self.ringCount)
        levelHistory.update(repeating: -120, count: Self.levelCapacity * 2)
        bandPeak = SIMD4(repeating: 0.025)
        loudPeak = Self.loudFloor
        fastLevel = 0; medLevel = 0; valleyLevel = 0; tensionSmooth = 0; fastPower = 0
        lowBase = 0; midBase = 0; highBase = 0; percMean = 0
        ossHead = 0; ossFilled = 0; tempoTick = 0
        estPeriod = 0; candidateLag = 0; candidateStreak = 0
        beatConfidence = 0; beatPhase = 0
        pulseLog = 1; pulseTargetLog = 1
        hopCount = 0
        lastBig = 0
        clickLevel = -1
        sinceLow = 1; sinceMid = 1; sinceSnap = 1; sinceDrop = 10
        lowReference = PassageReference(toe: Self.lowToe, knee: Self.lowKnee, steep: Self.lowSteep, up: 0.10, down: 0.25)
        midReference = PassageReference(toe: Self.midToe, knee: Self.midKnee, steep: Self.midSteep, up: 0.10, down: 0.25)
        mainDemand = .zero; otherDemand = .zero; rawDemand = .zero
        levelHead = 0; levelFilled = 0; dropOpen = 0
        kickEnv = 0; snareEnv = 0; snapEnv = 0; dropEnv = 0
        source.discard()
    }

    private func ingest(_ left: UnsafeRawPointer, _ right: UnsafeRawPointer?, count: Int, stride: Int, float32: Bool) {
        history.update(from: history + count, count: n - count)
        let dst = history + (n - count)
        let length = vDSP_Length(count)
        var gain: Float = right == nil ? 1 : 0.5
        if float32 {
            let l = left.assumingMemoryBound(to: Float.self)
            if let r = right?.assumingMemoryBound(to: Float.self) {
                vDSP_vadd(l, stride, r, stride, dst, 1, length)
                vDSP_vsmul(dst, 1, &gain, dst, 1, length)
            } else {
                vDSP_vsmul(l, stride, &gain, dst, 1, length)
            }
        } else {
            vDSP_vflt16(left.assumingMemoryBound(to: Int16.self), stride, dst, 1, length)
            if let r = right?.assumingMemoryBound(to: Int16.self) {
                vDSP_vflt16(r, stride, scratch, 1, length)
                vDSP_vadd(dst, 1, scratch, 1, dst, 1, length)
            }
            gain /= 32768
            vDSP_vsmul(dst, 1, &gain, dst, 1, length)
        }
    }

    // MARK: - Spectral analysis & tempo tracking

    private func analyzeHop(sampleRate: Float, dt: Float, centerTime: Double) -> RawHop {
        let half = n / 2
        let window = windows + (n == 2048 ? 0 : n == 4096 ? 2048 : 6144)
        vDSP_vmul(history, 1, window, 1, frame, 1, vDSP_Length(n))

        var split = DSPSplitComplex(realp: re, imagp: im)
        frame.withMemoryRebound(to: DSPComplex.self, capacity: half) {
            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
        }
        vDSP_fft_zrip(setup, &split, 1, vDSP_Length(n.trailingZeroBitCount), FFTDirection(FFT_FORWARD))
        vDSP_zvabs(&split, 1, mags, 1, vDSP_Length(half))
        var scale = 1 / Float(n)
        vDSP_vsmul(mags, 1, &scale, mags, 1, vDSP_Length(half))

        let binHz = sampleRate / Float(n)
        func bins(_ lowHz: Float, _ highHz: Float) -> (Int, Int) {
            let lo = min(half - 1, max(1, Int(lowHz / binHz)))
            return (lo, min(half, max(lo + 1, Int(highHz / binHz) + 1)))
        }
        func energy(_ loHz: Float, _ hiHz: Float) -> Float {
            let (lo, hi) = bins(loHz, hiHz)
            var e: Float = 0
            vDSP_svesq(mags + lo, 1, &e, vDSP_Length(hi - lo))
            return e
        }

        // 1. Macro loudness (slow ceiling, ~15 s half-life so breakdowns stay calm and drops hit 1).
        let loud = energy(Self.loudRange.0, Self.loudRange.1).squareRoot()
        loudPeak = max(loudPeak * powf(0.955, dt), max(loud, Self.loudFloor))
        let level = clamp01((loud / loudPeak - 0.04) / 0.96)
        // How much of that ceiling the sub-bass holds alone (a thin kick peaks near 0.4 of it, an 808 sits at 0.8).
        let heft = clamp01((energy(28, 110).squareRoot() / loudPeak - 0.35) / 0.45)

        // A few strong partials fill fewer bins than a burst of noise. Estimate the
        // fraction occupied by the mids as squared mean magnitude / mean power.
        // Weight it by signal level so a narrow peak in near silence cannot light up.
        let (toneLo, toneHi) = bins(310, 3150)
        var meanMagnitude: Float = 0
        vDSP_meanv(mags + toneLo, 1, &meanMagnitude, vDSP_Length(toneHi - toneLo))
        let tonePower = energy(310, 3150)
        let fill = meanMagnitude * meanMagnitude * Float(toneHi - toneLo) / max(tonePower, 1e-12)
        let tone = clamp01((0.65 - fill) / 0.40) * clamp01((tonePower.squareRoot() / loudPeak - 0.045) / 0.29)

        // 2. Four perceptual bands, loudness-aware so quiet intros don't inflate to 1.0.
        var rawBand = SIMD4<Float>.zero
        for b in 0..<4 {
            let (lo, hi) = bins(Self.bandLow[b], Self.bandHigh[b])
            var e: Float = 0
            vDSP_svesq(mags + lo, 1, &e, vDSP_Length(hi - lo))
            // RMS magnitude per band, perceptually compressed.
            rawBand[b] = powf(max(e / Float(hi - lo), 0).squareRoot(), 0.72)
        }
        bandPeak = pointwiseMax(bandPeak * powf(0.92, dt), pointwiseMax(rawBand, SIMD4(repeating: 0.015)))
        let relBands = pointwiseMin(rawBand / bandPeak, SIMD4(repeating: 1))
        let bands = relBands * (0.22 + 0.78 * level)

        // 3. Macro structure: fast/medium levels, recent quiet valley, and buildup tension.
        fastLevel += (level - fastLevel) * (1 - expf(-dt / 0.22))
        medLevel += (level - medLevel) * (1 - expf(-dt / 2.8))
        if fastLevel < valleyLevel {
            valleyLevel += (fastLevel - valleyLevel) * (1 - expf(-dt / 0.55))
        } else {
            valleyLevel += (fastLevel - valleyLevel) * (1 - expf(-dt / 4.2))
        }
        let bandSum = max(bands.x + bands.y + bands.z + bands.w, 0.08)
        let bright = (bands.z + bands.w) / bandSum
        let rising = clamp01((fastLevel - medLevel) * 2.6)
        let rawTension = clamp01(0.45 * bright * level + 0.35 * rising + 0.20 * level * level)
        tensionSmooth += (rawTension - tensionSmooth) * (1 - expf(-dt / 0.45))

        fastPower += (loud * loud - fastPower) * (1 - expf(-dt / 0.10))

        // 4. 16 narrow bands: how far each rose above what it held ~45 ms ago.
        //    Low and mid channels: the rise of the band's loudness-compressed energy as a share of the band's
        //    recent ceiling. High bands (hi-hat sparkle): log-ratio flux, as before.
        let peakDecay = powf(0.86, dt)
        let refDecay = expf(-dt / 0.045)
        let globalGate = clamp01((level - 0.05) / 0.16)
        var lowSum: Float = 0
        var midSum: Float = 0
        var highSum: Float = 0
        var lowCubes: Float = 0
        var lowEnergy: Float = 0
        var upperBass: Float = 0
        var midEnergy: Float = 0
        for b in 0..<Self.fluxBands {
            let (lo, hi) = bins(fluxEdge[b], fluxEdge[b + 1])
            var e: Float = 0
            vDSP_svesq(mags + lo, 1, &e, vDSP_Length(hi - lo))
            let recent = fluxRecent + b * 4
            let ceiling = max(fluxCeiling[b] * peakDecay, e)
            let reference = max(fluxReference[b] * refDecay, recent[3])
            fluxCeiling[b] = ceiling
            fluxReference[b] = reference
            let base = max(reference, recent[2] * 0.5)
            if b >= Self.midEndBand {
                let floor = ceiling * 0.012 + 1e-12
                let jump = min(max(log2f((e + floor) / (base + floor)), 0), 3.0)
                let loudEnough = clamp01((e / max(ceiling, 1e-12) - 0.04) / 0.24) * globalGate
                highSum += jump * loudEnough
            }
            if b < Self.midFirstBand + Self.midBandCount {
                let top = max(ceiling, 1e-12)
                let rise = max(powf(e / top, Self.compress) - powf(min(base, top) / top, Self.compress), 0) * globalGate
                if b < Self.lowBands {
                    lowSum += rise
                    lowCubes += rise * rise * rise
                    lowEnergy += e
                    if b >= 2 { upperBass += e }
                } else if b >= Self.midFirstBand {
                    midSum += rise
                    midEnergy += e
                }
            }
            recent[3] = recent[2]; recent[2] = recent[1]; recent[1] = recent[0]; recent[0] = e
        }
        // Low channel: the cubic mean over its bands. A kick, or a snare's body, fills a few neighbouring bands
        // close to their ceilings; a bass note under a hat, or a mix swelling back after the kick, lifts all
        // of them a little. The plain mean cannot tell the two (0.26 against 0.21 on one track); the cubic
        // mean can (0.57 against 0.25).
        let low = labCubic ? cbrtf(lowCubes / Float(Self.lowBands)) : lowSum / Float(Self.lowBands)
        let mid = midSum / Float(Self.midBandCount)
        #if WAVE_LAB
        if labMidLearn {
            let (lo, hi) = bins(300, 8000)
            labNoise[hopCount % 64] = labFlatness(lo, hi)
        }
        #endif

        let highFlux = highSum / Float(Self.fluxBands - Self.midEndBand)

        warmup += 1
        let armed = warmup > 8

        // 5. Tempo, beat phase and pulse rate.
        if armed {
            // The tempo keeps the plain mean of the low bands (what it was tuned on).
            updateTempo(onset: 4 * (lowSum / Float(Self.lowBands) + mid), dt: dt)
        }
        let tempoHz: Float = estPeriod > 0 ? 1.0 / (estPeriod * dt) : 0
        if tempoHz > 0 {
            // The pulse rate is the tempo folded into one octave: the octave nearest to where the pulse
            // already is, so a tracker that hops to double or half does not move it, unless that leaves
            // 72–176 BPM. It is only ever eased towards (3 s), never set.
            var target = log2f(tempoHz)
            target += (pulseTargetLog - target).rounded()
            while target < log2f(72.0 / 60.0) { target += 1 }
            while target > log2f(176.0 / 60.0) { target -= 1 }
            pulseTargetLog = target
        }
        pulseLog += (pulseTargetLog - pulseLog) * (1 - expf(-dt / 3.0))

        return RawHop(
            time: centerTime,
            bands: bands,
            level: level,
            tension: tensionSmooth,
            heft: heft,
            tone: tone,
            low: low,
            mid: mid,
            lowEnergy: lowEnergy,
            upperBass: upperBass,
            midEnergy: midEnergy,
            highFlux: highFlux,
            levelDb: 10 * log10f(max(fastPower, 1e-12)),
            tempoHz: tempoHz,
            pulseHz: powf(2, pulseLog),
            beatConf: beatConfidence,
            beatPhase: beatPhase,
            armed: armed
        )
    }

    /// Online tempo from the autocorrelation of the onset signal. A candidate beat lag is scored by a comb
    /// over 1 to 4 of its periods: the true beat (and its double / half) has every tooth on something that
    /// repeats, lags at 3/4 or 3/2 of the beat do not, however strong their first tooth is.
    private func updateTempo(onset: Float, dt: Float) {
        // Subtract the local mean (~0.35 s) so sustained rumble doesn't create false periodicity.
        percMean += (onset - percMean) * (1 - expf(-dt / 0.35))
        let value = max(onset - percMean * 0.85, 0)
        let cap = Self.ossCapacity
        oss[ossHead] = value
        oss[ossHead + cap] = value
        ossHead = (ossHead + 1) % cap
        ossFilled = min(ossFilled + 1, cap)
        #if WAVE_LAB
        labOss = value
        #endif

        // Advance the beat phase every hop.
        if estPeriod > 1 {
            beatPhase += 1.0 / estPeriod
            if beatPhase >= 1 { beatPhase -= floorf(beatPhase) }
        }

        tempoTick += 1
        let every = max(4, Int((0.186 / dt).rounded()))
        guard tempoTick >= every else { return }
        tempoTick = 0

        // Search 68...186 BPM.
        let minLag = max(18, min(Self.maxLagCap - 2, Int((60.0 / (186.0 * dt)).rounded())))
        let maxLag = max(minLag + 2, min(Self.maxLagCap - 1, Int((60.0 / (68.0 * dt)).rounded())))
        guard ossFilled > maxLag + 44 else { return }

        // One past the newest onset value, in the upper copy: everything before it is contiguous history.
        let end = UnsafePointer(oss) + ossHead + cap
        let window = min(ossFilled, Int((8.0 / dt).rounded()))
        var meanEnergy: Float = 0
        vDSP_svesq(end - window, 1, &meanEnergy, vDSP_Length(window))
        meanEnergy /= Float(window)

        // Almost no rhythmic energy (silence / pad / pure ambient): confidence decays, the tempo is kept.
        if meanEnergy < 0.012 {
            beatConfidence *= expf(-dt * Float(every) / 1.4)
            return
        }

        // Autocorrelation up to 4 beats, as far as the history reaches.
        let acHigh = min(Self.acCapacity - 1, min(4 * maxLag + 4, ossFilled - 64))
        guard acHigh >= maxLag else { return }
        for lag in (minLag - 1)...acHigh {
            let count = min(window, ossFilled - lag)
            var sum: Float = 0
            vDSP_dotpr(end - count, 1, end - count - lag, 1, &sum, vDSP_Length(count))
            autocorr[lag] = sum / Float(count)
        }
        // A tooth of the comb at `k` periods: the best value near k x lag (a beat is rarely a whole number of hops).
        @inline(__always) func tooth(_ lag: Int, _ k: Int, _ slack: Int) -> Float {
            let centre = lag * k
            guard centre + slack <= acHigh else { return -1 }
            var best: Float = 0
            for i in (centre - slack)...(centre + slack) { best = max(best, autocorr[i]) }
            return best
        }

        var bestLag = minLag
        var bestScore: Float = 0
        var sumScore: Float = 0
        var count = 0
        let alpha: Float = 0.25
        for lag in minLag...maxLag {
            // Mean, weakest and strongest of the teeth that fit into the history. The true beat has all of
            // them and one of them is the bar, the strongest line there is; a lag at 3/4 or 3/2 of the beat
            // misses a tooth (2.25 or 4.5 beats repeat nothing) and has none on the bar.
            var total = autocorr[lag]
            var weakest = total
            var strongest = total
            var teeth: Float = 1
            for k in 2...4 {
                let v = tooth(lag, k, k == 2 ? 1 : 2)
                if v >= 0 { total += v; weakest = min(weakest, v); strongest = max(strongest, v); teeth += 1 }
            }
            // A wide log-BPM prior peaking near 124 BPM: it only chooses between a beat and its double / half.
            let bpm = 60.0 / (Float(lag) * dt)
            let oct = log2f(bpm / 124.0)
            let prior = expf(-0.5 * (oct / 1.2) * (oct / 1.2))
            let raw = (0.4 * total / teeth + 0.3 * weakest + 0.3 * strongest) * prior
            let s = tempoScore[lag] + (raw - tempoScore[lag]) * alpha
            tempoScore[lag] = s
            sumScore += s
            count += 1
            if s > bestScore {
                bestScore = s
                bestLag = lag
            }
        }

        let avgScore = sumScore / max(Float(count), 1)
        let ratio = bestScore / max(avgScore, 1e-6)
        // How far the best lag stands out of the rest. The comb score is flatter over the lags than v7's
        // two-term score; this mapping gives the same confidence as v7 did on the tracks v7 had right.
        let rawConf = clamp01((ratio - 1.475) / 0.75) * clamp01((meanEnergy - 0.012) / 0.05)
        let step = dt * Float(every)
        let confRate: Float = rawConf > beatConfidence ? (1 / 0.9) : (1 / 1.6)
        beatConfidence += (rawConf - beatConfidence) * (1 - expf(-step * confRate))
        #if WAVE_LAB
        labBestLag = bestLag
        #endif

        // Hysteresis: follow the current lag closely; move to another one only when it has been clearly
        // better for ~2 s (longer, and by more, when it is just the double or half of the current one).
        if estPeriod < 1 {
            // The first estimate waits until every candidate has three teeth (~3.5 s): one tooth cannot tell
            // the beat from 3/4 of it.
            if beatConfidence > 0.2, ossFilled >= 3 * maxLag + 66 { estPeriod = Float(bestLag) }
        } else {
            let curLag = max(minLag, min(maxLag, Int(estPeriod.rounded())))
            if abs(bestLag - curLag) <= 2 {
                candidateStreak = 0
            } else {
                let octave = abs(bestLag - 2 * curLag) <= 3 || abs(2 * bestLag - curLag) <= 3
                let margin: Float = octave ? 1.5 : 1.15
                if bestScore > tempoScore[curLag] * margin {
                    if abs(bestLag - candidateLag) <= 2 {
                        candidateStreak += 1
                        if Float(candidateStreak) * step >= (octave ? 4.0 : 2.0) {
                            estPeriod = Float(bestLag)
                            candidateStreak = 0
                        }
                    } else {
                        candidateLag = bestLag
                        candidateStreak = 1
                    }
                } else {
                    candidateStreak = max(0, candidateStreak - 1)
                }
            }
            // Refine the period on the farthest tooth available (4 beats give a quarter-hop resolution).
            let cur = max(minLag, min(maxLag, Int(estPeriod.rounded())))
            var k = 4
            while k > 1, cur * k + k + 2 > acHigh { k /= 2 }
            let centre = Int((estPeriod * Float(k)).rounded())
            if centre - k - 2 >= minLag - 1, centre + k + 2 <= acHigh {
                var at = centre
                for i in (centre - k - 1)...(centre + k + 1) where autocorr[i] > autocorr[at] { at = i }
                let a = autocorr[at - 1], b = autocorr[at], c = autocorr[at + 1]
                let bend = a - 2 * b + c
                let shift: Float = bend < 0 ? min(max(0.5 * (a - c) / bend, -0.5), 0.5) : 0
                let refined = (Float(at) + shift) / Float(k)
                if abs(refined - estPeriod) < 2.5 { estPeriod += (refined - estPeriod) * 0.2 }
            }
        }

        // Phase estimation via comb sum over the last 6 beats for the locked period.
        guard estPeriod >= Float(minLag), beatConfidence > 0.12 else { return }
        let p = max(minLag, Int(estPeriod.rounded()))
        var bestOff = 0
        var bestComb: Float = -1
        for off in 0..<p {
            var comb: Float = 0
            var w: Float = 1.0
            for k in 0..<6 {
                let back = off + k * p
                if back >= ossFilled { break }
                comb += w * end[-1 - back]
                w *= 0.82
            }
            if comb > bestComb {
                bestComb = comb
                bestOff = off
            }
        }
        // `bestOff == 0` means a beat occurred right now -> target phase is 0.0.
        let obsPhase = Float(bestOff) / Float(p)
        var err = obsPhase - beatPhase
        if err > 0.5 { err -= 1 }
        if err < -0.5 { err += 1 }
        // The phase is corrected every `every` hops by 0.14 x confidence: a quarter of v7's pull per second
        // (v7 corrected every 4 hops). With the full pull the phase scattered more on the tracks measured.
        beatPhase += err * (labFullPull ? 1 - powf(1 - 0.14 * beatConfidence, Float(every) / 4) : 0.14 * beatConfidence)
        if beatPhase < 0 { beatPhase += 1 }
        if beatPhase >= 1 { beatPhase -= 1 }
    }

    // MARK: - Events

    private func pushAndEmit(_ newest: RawHop, dt: Float) {
        let size = Self.ringCount
        ring[hopCount % size] = newest
        hopCount += 1
        // Decisions are made `look` hops behind the newest analysis.
        let look = max(6, min(size - 8, Int((Self.lookSeconds / dt).rounded())))
        guard hopCount >= look + 3 else { return }
        let at = hopCount - 1 - look
        @inline(__always) func hop(_ rel: Int) -> RawHop {
            ring[(at + rel + size) % size]
        }
        let c = hop(0)

        // Slow means of the onset functions.
        let baseK = 1 - expf(-dt / 0.45)
        lowBase += (c.low - lowBase) * baseK
        midBase += (c.mid - midBase) * baseK
        highBase += (c.highFlux - highBase) * baseK

        sinceLow += dt
        sinceMid += dt
        sinceSnap += dt
        sinceDrop += dt
        lowReference.tick(dt)
        midReference.tick(dt)
        // Density, slowly and smoothly. Main hits keep their strength up to `strongRate` a second and are scaled
        // together above it. Everything else is scaled by one factor, `share`: what the main hits leave under
        // `roomRate`, over what the rest asks for. A hit between lesser and main (0.75...0.95) is blended, so
        // there is no edge for a repeating sound to straddle.
        let meterK = 1 - expf(-dt / Self.meterTime)
        mainDemand.x -= mainDemand.x * meterK
        mainDemand.y += (mainDemand.x - mainDemand.y) * meterK
        otherDemand.x -= otherDemand.x * meterK
        otherDemand.y += (otherDemand.x - otherDemand.y) * meterK
        rawDemand.x -= rawDemand.x * meterK
        rawDemand.y += (rawDemand.x - rawDemand.y) * meterK
        // Crowding: 0 while the passage asks for no more main lights than `strongRate` a second, 1 from
        // `crowdFull` times that. Where it is above 0 the low curve moves up (the biggest hits keep full
        // strength, the next ones become the lesser ones) and hits with a drum's attack are preferred, instead
        // of every light being scaled by the same factor.
        let crowding = smooth(SIMD2(1, Self.crowdFull), rawDemand.y / Self.strongRate)
        let stretch = 1 + (Self.crowdStretch - 1) * crowding
        var mainGain: Float = 1
        var share: Float = 1
        if labCeiling {
            mainGain = min(Self.strongRate / max(mainDemand.y, 0.01), 1)
            let room = max(Self.roomRate - mainDemand.y * mainGain, 0)
            share = min(max(room / max(otherDemand.y, 0.01), Self.leastShare), 1)
        }
        @inline(__always) func smooth(_ edge: SIMD2<Float>, _ x: Float) -> Float {
            let t = clamp01((x - edge.x) / (edge.y - edge.x))
            return t * t * (3 - 2 * t)
        }

        var kickPeak: Float = 0
        var snarePeak: Float = 0
        var snapPeak: Float = 0
        var dropPeak: Float = 0

        if c.armed {
            // A hit whose light starts on this hop: the onset function reaches 0.7 of its coming peak here
            // (the analysis window is then centred on the drum's first sample, give or take a hop). The peak
            // is the largest value within `riseSpan`: a rise lasts 4–6 hops and is seldom smooth, so "the
            // first local maximum" would be a lottery. 0.7 and not less: a lesser hit a few hops before a
            // main one must not pass for the start of the main one's rise. Returns the peak's offset, or -1.
            // (never more hops than the ring keeps behind the decision point)
            let span = max(3, min(min(look - 2, size - 2 - look), Int((Self.riseSpan / dt).rounded())))
            @inline(__always) func value(_ rel: Int, _ mid: Bool) -> Float {
                let h = hop(rel)
                return mid ? h.mid : h.low
            }
            @inline(__always) func hitStarting(at from: Int, _ mid: Bool, _ base: Float) -> Int {
                var peakAt = from
                var peak = value(from, mid)
                for rel in (from + 1)...(from + span) {
                    let v = value(rel, mid)
                    if v > peak { peak = v; peakAt = rel }
                }
                guard peak >= Self.onsetFloor, peak - 0.6 * base >= Self.onsetFloor,
                      value(from, mid) >= 0.7 * peak, value(from - 1, mid) < 0.7 * peak else { return -1 }
                return peakAt
            }
            // The hit whose light belongs on hop `now`, if any (its peak's offset, or -1). Normally its rise
            // starts here. But the rise is measured against what the band held a moment ago, so a lesser hit
            // a few hops before a main one looks as big as the main one's own rise: where the channel's
            // plain energy at the start of the rise is still under a quarter of what it reaches, the light
            // waits for the hop where it gets there, i.e. for the main hit.
            @inline(__always) func hitLitHere(_ mid: Bool, _ base: Float, at now: Int = 0) -> Int {
                var found = -1
                var foundPeak: Float = 0
                for start in stride(from: now - span, through: now, by: 1) {
                    let peakAt = hitStarting(at: start, mid, base)
                    guard peakAt >= start else { continue }
                    var top: Float = 0
                    for rel in start...(start + span) {
                        let h = hop(rel)
                        top = max(top, mid ? h.midEnergy : h.lowEnergy)
                    }
                    var lit = start
                    while lit < peakAt {
                        let h = hop(lit)
                        if (mid ? h.midEnergy : h.lowEnergy) >= 0.25 * top { break }
                        lit += 1
                    }
                    if lit == now, value(peakAt, mid) > foundPeak {
                        found = peakAt
                        foundPeak = value(peakAt, mid)
                    }
                }
                return found
            }
            // The stronger of two close hits gets the light: a hit steps aside when the onset function climbs
            // clearly above its peak within `minGap` of its start (plus a hop for the other one's rise). Not
            // further: a hit that could have its own light must not be dropped for the one after it.
            let reach = min(look, Int(Self.minGap / dt) + 1)
            @inline(__always) func strongerFollows(_ peakAt: Int, _ mid: Bool) -> Bool {
                let v = value(peakAt, mid) * 1.15
                var rel = peakAt + 1
                while rel <= reach {
                    if value(rel, mid) > v { return true }
                    rel += 1
                }
                return false
            }

            // One sound, one light. A hit can show in both channels (a kick with its click, a kick with a clap on
            // it, a snare with body); the two starts are then a few hops apart at most. The big light is the
            // low channel's; the small light shows only what the big one leaves (nothing under a full kick).

            #if WAVE_LAB
            labLowSize = 0; labMidSize = 0
            #endif
            // --- 1. LOW CHANNEL (kick, 808, bass attack; a snare's body) ---
            // In a fast kick roll the 45 ms flux reference still holds the previous kick.
            // Look for a fresh attack after a deep valley, rising back to a comparable
            // bass peak within three hops. Require the upper bass to lead the attack:
            // the sub alone can swell back after the first kick.
            func rollStrength() -> Float {
                guard sinceLow >= Self.rollGap, sinceLow <= 0.125, lastBig >= 0.75 else { return 0 }
                let back = Int((sinceLow / dt).rounded())
                guard back <= min(at, size - look - 1), back >= 4 else { return 0 }
                func peakEnergy(_ start: Int) -> Float {
                    max(hop(start).lowEnergy, hop(start + 1).lowEnergy,
                        hop(start + 2).lowEnergy, hop(start + 3).lowEnergy)
                }
                let previous = peakEnergy(-back)
                let peak = peakEnergy(0)
                guard previous > 0, peak >= 0.55 * previous,
                      min(hop(-2).lowEnergy, hop(-1).lowEnergy) < 0.35 * min(previous, peak),
                      c.lowEnergy >= 0.30 * peak, c.upperBass >= 0.60 * c.lowEnergy,
                      max(c.low, hop(1).low) >= Self.onsetFloor,
                      max(hop(1).heft, hop(2).heft, hop(3).heft) >= 0.6 else { return 0 }
                return min(1, (peak / previous).squareRoot())
            }
            // Only a hit the ordinary path would miss belongs to a roll. One that gets its own light within
            // the next hops keeps it: taken early it would light before its weight arrives, and it would not
            // teach the reference that sizes the hits after it.
            func ordinaryHitFollows() -> Bool {
                for rel in 0...min(3, look - span) where sinceLow + Float(rel) * dt >= Self.minGap {
                    let peakAt = hitLitHere(false, lowBase, at: rel)
                    if peakAt >= 0, !(labStronger && strongerFollows(peakAt, false)),
                       lowReference.peek(value(peakAt, false), stretch: stretch) >= 0.6 { return true }
                }
                return false
            }
            var rated = rollStrength()
            if rated > 0, ordinaryHitFollows() { rated = 0 }
            var lowPeakAt = rated == 0 ? hitLitHere(false, lowBase) : -1
            if lowPeakAt >= 0, labStronger, strongerFollows(lowPeakAt, false) { lowPeakAt = -1 }
            if lowPeakAt >= 0, sinceLow >= Self.minGap {
                let raw = value(lowPeakAt, false)
                var size = raw
                let asked = lowReference.peek(raw)
                rawDemand.x += asked * smooth(SIMD2(0.60, 0.90), asked) / Self.meterTime
                // A drum has an attack in the mid bands (the kick's click, the snare's rattle); a bass note or
                // the mix swelling back after a kick has none. Where the passage's main low hits have one,
                // a low rise without it counts as a smaller hit. The reference follows the weaker clicks of
                // the main hits, so a passage whose kicks have no click demotes nothing.
                var attack: Float = 0
                for rel in -2...3 { attack = max(attack, hop(rel).mid) }
                let isMain = size >= Self.mainShare * max(lowReference.level, Self.referenceFloor)
                if labDrum, clickLevel > Self.onsetFloor {
                    let least = Self.drumless - (Self.drumless - Self.crowdDrumless) * crowding
                    size *= least + (1 - least) * smooth(Self.drumRange, attack / clickLevel)
                }
                if isMain {
                    // (Crowded: the reference turns to the stronger attacks, so that the hits without one
                    // stop defining what a main hit of the passage sounds like.)
                    let turn = Self.crowdTurn * crowding
                    let rate = attack > clickLevel ? 0.05 + 0.30 * turn : 0.35 - 0.30 * turn
                    clickLevel = clickLevel < 0 ? attack : clickLevel + (attack - clickLevel) * rate
                }
                #if WAVE_LAB
                labLowSize = size
                #endif
                rated = lowReference.take(size, stretch: stretch)
            }
            if rated > 0 {
                // The main share of the hit keeps its strength, the rest takes the common share.
                let main = smooth(SIMD2(0.60, 0.90), rated)
                mainDemand.x += rated * main / Self.meterTime
                otherDemand.x += rated * (1 - main) / Self.meterTime
                let strength = rated * (main * mainGain + (1 - main) * share)
                if strength >= Self.minStrength {
                    kickPeak = strength
                    sinceLow = 0
                    lastBig = rated
                }
            }

            // --- 2. MID CHANNEL (snare, clap, stab, riff note) ---
            var midPeakAt = hitLitHere(true, midBase)
            if midPeakAt >= 0, labStronger, strongerFollows(midPeakAt, true) { midPeakAt = -1 }
            if midPeakAt >= 0 {
                // The big light this sound has (sent within the last 60 ms) or is about to get.
                var big: Float = 0
                if labFuse {
                    if sinceLow < Self.fuseSeconds { big = lastBig }
                    for rel in -2...4 {
                        let peakAt = hitStarting(at: rel, false, lowBase)
                        if peakAt >= rel { big = max(big, lowReference.peek(value(peakAt, false), stretch: stretch)) }
                    }
                }
                // What the big light leaves is the mid sound: a kick's click is not one, and does not teach the
                // mid reference what a main mid hit is.
                let full = value(midPeakAt, true)
                let own = full * (1 - min(big, 1))
                var left: Float = 0
                if labMidLearn {
                    // Lab variant (BRIEF-3, task C): the mid part of a fused hit also teaches the mid reference
                    // when it is a noise burst (a snare, a clap) and not a click.
                    #if WAVE_LAB
                    var noise: Float = 0
                    for rel in (midPeakAt - 1)...(midPeakAt + 1) where at + rel >= 0 { noise = max(noise, labNoise[(at + rel) % 64]) }
                    let teach = own + (full - own) * smooth(Self.labNoiseRange, noise)
                    if teach >= Self.onsetFloor { _ = midReference.take(teach) }
                    left = own >= Self.onsetFloor ? midReference.peek(own) : 0
                    #endif
                } else {
                    left = own >= Self.onsetFloor ? midReference.take(own) : 0
                }
                #if WAVE_LAB
                labMidSize = own
                #endif
                if left >= Self.minStrength, sinceMid >= Self.minGap {
                    otherDemand.x += left / Self.meterTime
                    let strength = left * share
                    if strength >= Self.minStrength {
                        snarePeak = strength
                        sinceMid = 0
                    }
                }
            }

            // --- 3. HI-HAT / TREBLE SPARKLE (unchanged) ---
            let h1 = hop(-1), h3 = hop(1)
            let isHighPeak = c.highFlux >= h1.highFlux && c.highFlux > h3.highFlux
            if isHighPeak {
                let highExcess = max(c.highFlux - highBase * 0.65, 0)
                let rawSnap = clamp01((highExcess - 0.55) / 1.30)
                if rawSnap > 0.20, sinceSnap >= 0.09 {
                    snapPeak = rawSnap
                    sinceSnap = 0
                }
            }

            // --- 4. SECTION CHANGE ---
            // A vocal pickup can lead the bass by a beat. Let the level rise arm
            // the change, then timestamp it at the first weighty low attack.
            let levelCap = Self.levelCapacity
            let windowHops = min(levelCap, Int((Self.dropWindow / dt).rounded()))
            let excludeHops = Int((Self.dropExclude / dt).rounded())
            if levelFilled >= windowHops {
                var before: Float = -120
                let end = UnsafePointer(levelHistory) + levelHead + levelCap
                vDSP_maxv(end - windowHops, 1, &before, vDSP_Length(windowHops - excludeHops))
                var ahead: Float = 0
                var n: Float = 0
                for rel in 2...look { ahead += hop(rel).levelDb; n += 1 }
                ahead /= n
                // `before > -100`: something was sounding. The first hit after silence is a start, not a change.
                if ahead - before >= Self.dropStepDb, before > -100, hop(look).level > 0.5 { dropOpen = 0.9 }
            }
            if dropOpen > 0 {
                dropOpen -= dt
                if kickPeak >= 0.7, sinceDrop > 1.5 {
                    // Already buffered by the onset picker. A short click or
                    // a loud vowel alone has little energy here (28–110 Hz).
                    var weight: Float = 0
                    for rel in 2...look { weight += hop(rel).heft }
                    if weight >= 0.22 * Float(look - 1) {
                        dropPeak = max(kickPeak, 0.9)
                        sinceDrop = 0
                        dropOpen = 0
                    }
                }
            }
            levelHistory[levelHead] = c.levelDb
            levelHistory[levelHead + levelCap] = c.levelDb
            levelHead = (levelHead + 1) % levelCap
            levelFilled = min(levelFilled + 1, levelCap)
        }

        // Crisp short envelopes (~50 ms) so 30 fps displays never miss a peak,
        // yet adjacent peaks at 180 BPM remain cleanly separated.
        let envDecay = expf(-dt / 0.048)
        kickEnv = max(kickEnv * envDecay, kickPeak)
        snareEnv = max(snareEnv * envDecay, snarePeak)
        snapEnv = max(snapEnv * expf(-dt / 0.065), snapPeak)
        dropEnv = max(dropEnv * envDecay, dropPeak)

        #if WAVE_LAB
        if let labTrace {
            withVaList([c.time, Double(c.low), Double(c.mid), Double(c.highFlux), Double(c.level), Double(c.levelDb),
                        Double(labOss), Double(estPeriod), labBestLag, Double(c.tempoHz * 60), Double(c.pulseHz * 60),
                        Double(c.beatConf), Double(c.beatPhase), Double(kickPeak), Double(snarePeak), Double(snapPeak), Double(dropPeak),
                        Double(lowReference.level), Double(midReference.level), Double(mainDemand.y), Double(otherDemand.y), Double(share), Double(mainGain),
                        Double(labLowSize), Double(labMidSize), Double(rawDemand.y), Double(crowding)]) {
                _ = vfprintf(labTrace, "%.5f,%.4f,%.4f,%.4f,%.4f,%.2f,%.4f,%.3f,%ld,%.2f,%.2f,%.3f,%.4f,%.3f,%.3f,%.3f,%.3f,%.4f,%.4f,%.3f,%.3f,%.3f,%.3f,%.4f,%.4f,%.3f,%.3f\n", $0)
            }
        }
        #endif

        var out = SpectrumFrame()
        out.bands = c.bands
        out.kick = kickEnv
        out.snare = snareEnv
        out.lowHit = kickPeak
        out.midHit = snarePeak
        out.snap = snapEnv
        out.level = c.level
        out.tension = c.tension
        out.heft = c.heft
        // Persistence across ~90 ms suppresses isolated clicks. Reuse the event
        // picker's lookahead, and never reach behind the start of this stream.
        let side = min(look, size - look - 1, max(1, Int((0.045 / dt).rounded())))
        if at >= side {
            out.sustainedTone = cbrtf(hop(-side).tone * c.tone * hop(side).tone)
        }
        out.drop = dropEnv
        out.tempoHz = c.tempoHz
        out.pulseHz = c.pulseHz
        out.beatConfidence = c.beatConf
        out.beatPhase = c.beatPhase
        source.append(out, at: c.time)
    }

    // Lab switches (measuring one rule at a time). Constants in the app build.
    #if WAVE_LAB
    private let labTrace: UnsafeMutablePointer<FILE>? = {
        guard let p = ProcessInfo.processInfo.environment["YM_TRACE"], let f = fopen(p, "w") else { return nil }
        fputs("t,low,mid,highFlux,level,levelDb,oss,estPeriod,bestLag,bpm,pulseBpm,beatConf,beatPhase,kickPeak,snarePeak,snapPeak,dropPeak,lowRef,midRef,mainDemand,otherDemand,share,mainGain,lowSize,midSize,rawDemand,crowding\n", f)
        return f
    }()
    /// YM_SW bits: 1 = first hit wins (no "stronger follows"), 2 = the low size is the plain mean over its bands, 4 = no density control, 8 = a low rise without a mid attack is not demoted,
    /// 64 = the mid part of a fused hit teaches the mid reference when it is a noise burst (task C, variant b),
    /// 16 = coincident hits are not fused (a kick's click fires the small light too),
    /// 32 = the beat phase is pulled as hard per second as in v7 (four times the delivered pull).
    private let labSwitch: Int = Int(ProcessInfo.processInfo.environment["YM_SW"] ?? "0") ?? 0
    /// YM_P = comma-separated overrides of the tunable constants, by index (empty = the delivered value).
    private static func lab(_ i: Int, _ value: Float) -> Float {
        let parts = (ProcessInfo.processInfo.environment["YM_P"] ?? "").split(separator: ",", omittingEmptySubsequences: false)
        return i < parts.count ? Float(parts[i]) ?? value : value
    }
    private var labOss: Float = 0
    private var labLowSize: Float = 0
    private var labMidSize: Float = 0
    private var labBestLag = 0
    private var labStronger: Bool { labSwitch & 1 == 0 }
    private var labCubic: Bool { labSwitch & 2 == 0 }
    private var labMidLearn: Bool { labSwitch & 64 != 0 }
    /// Flatness of the spectrum's rise (300 Hz - 8 kHz, against 4 hops before) above which a fused hit's mid
    /// part counts as a noise burst: blended between the two values.
    private static let labNoiseRange = SIMD2<Float>(lab(13, 0.15), lab(14, 0.22))
    private let labSpectrum: UnsafeMutablePointer<Float> = { let p = UnsafeMutablePointer<Float>.allocate(capacity: 512 * 5); p.initialize(repeating: 0, count: 512 * 5); return p }()
    private let labRise: UnsafeMutablePointer<Float> = { let p = UnsafeMutablePointer<Float>.allocate(capacity: 1024); p.initialize(repeating: 0, count: 1024); return p }()
    private let labNoise: UnsafeMutablePointer<Float> = { let p = UnsafeMutablePointer<Float>.allocate(capacity: 64); p.initialize(repeating: 0, count: 64); return p }()
    private var labSpectrumHead = 0
    /// Geometric over arithmetic mean of the bins' power rise against 4 hops ago (0 = a few partials rose,
    /// about 0.25 = a noise burst).
    private func labFlatness(_ lo: Int, _ hi: Int) -> Float {
        let count = min(hi - lo, 512)
        let now = labSpectrum + labSpectrumHead * 512
        let before = labSpectrum + ((labSpectrumHead + 1) % 5) * 512
        let rise = labRise, logs = labRise + 512
        vDSP_vsq(mags + lo, 1, now, 1, vDSP_Length(count))
        vDSP_vsub(before, 1, now, 1, rise, 1, vDSP_Length(count))
        var zero: Float = 0
        vDSP_vthr(rise, 1, &zero, rise, 1, vDSP_Length(count))
        var mean: Float = 0
        vDSP_meanv(rise, 1, &mean, vDSP_Length(count))
        labSpectrumHead = (labSpectrumHead + 1) % 5
        guard mean > 1e-14 else { return 0 }
        var eps = mean * 1e-4
        vDSP_vsadd(rise, 1, &eps, rise, 1, vDSP_Length(count))
        var n32 = Int32(count)
        vvlogf(logs, rise, &n32)
        var meanLog: Float = 0
        vDSP_meanv(logs, 1, &meanLog, vDSP_Length(count))
        return expf(meanLog) / (mean + eps)
    }
    private var labDrum: Bool { labSwitch & 8 == 0 }
    private var labFuse: Bool { labSwitch & 16 == 0 }
    private var labCeiling: Bool { labSwitch & 4 == 0 }
    private var labFullPull: Bool { labSwitch & 32 != 0 }
    #else
    @inline(__always) private static func lab(_ i: Int, _ value: Float) -> Float { value }
    private let labStronger = true
    private let labCubic = true
    private let labMidLearn = false
    private let labDrum = true
    private let labFuse = true
    private let labCeiling = true
    private let labFullPull = false
    #endif

    @inline(__always) private func clamp01(_ x: Float) -> Float { min(max(x, 0), 1) }
    @inline(__always) private func mix(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }
}
