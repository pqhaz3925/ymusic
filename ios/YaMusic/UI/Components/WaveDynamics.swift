import CoreGraphics
import Foundation

/// Must match `WaveUniforms` in WaveBlob.metal (all `SIMD4<Float>` for zero padding ambiguity).
nonisolated struct WaveUniforms {
    /// x = bass, y = lowMid (vocals/chords), z = highMid (lead/presence), w = treble.
    var bands = SIMD4<Float>.zero
    /// x = kickPunch (elastic breath), y = sparkle (treble shimmer), z = energy (macro loudness), w = sway (slow bass).
    var pulse = SIMD4<Float>.zero
    /// x = melody (smooth vocal+mid glow), y = tension (buildup/storm charge), z = beatConfidence, w = beatPeriod (s).
    var music = SIMD4<Float>(0, 0, 0, 0.5)
    /// Travel in radians, xy = left/right folds, zw = slower cross-currents carrying pigment.
    var fluid = SIMD4<Float>.zero
    /// xy = travel in the left/right eddies, z = forward travel, w = shadow depth during a bass break.
    var ink = SIMD4<Float>.zero
    /// Successively older pigment, from the leading edge to the interior of a fold.
    var dye = SIMD4<Float>.zero

    /// 3 localized internal thunder blooms (kick): xy = zone (-1...1), z = age (s), w = amp (0...1.6).
    var thunder0 = SIMD4<Float>(0, 0, 100, 0)
    var thunder1 = SIMD4<Float>(0, 0, 100, 0)
    var thunder2 = SIMD4<Float>(0, 0, 100, 0)

    /// 2 crisp ridge discharges (snare/clap): xy = zone (-1...1), z = age (s), w = amp (0...1).
    var ridge0 = SIMD4<Float>(0, 0, 100, 0)
    var ridge1 = SIMD4<Float>(0, 0, 100, 0)
    /// xy = treble attack coincident with each ridge, zw unused.
    var ridgeEdge = SIMD4<Float>.zero

    /// 1 rolling wave on a section change:
    /// xy = originating thunder zone, z = age (s), w = amp (0...1).
    var bolt = SIMD4<Float>(0, 0, 100, 0)

    /// Cover palette in OKLab (xyz), w unused.
    var lab0 = SIMD4<Float>.zero
    var lab1 = SIMD4<Float>.zero
    var lab2 = SIMD4<Float>.zero
    var lab3 = SIMD4<Float>.zero

    /// xy = drawable size in pixels, zw = touch point in drawable pixels.
    var view = SIMD4<Float>.zero
    /// x = time, y = flow (smooth wind + elastic BPM-paced surge), z = touchAmt, w = intensity.
    var clocks = SIMD4<Float>(0, 0, 0, WaveSmoother.idleIntensity)
    /// x = dim, y = beatCos, z = weight of the low end, w = extra rim on a close follow-up.
    var misc = SIMD4<Float>(1, 0, 0, 0)
    /// xy = vertical and horizontal offsets in wave heights, z = unrevealed fraction, w = extra fold opacity.
    var framing = SIMD4<Float>.zero
}

/// Turns what the analyser hears into the living storm-cloud motion of the backdrop, one display
/// frame at a time:
///   - Geometry warps are driven strictly by smooth/eased quantities (no twitching shapes).
///   - The flow (how fast the picture travels) follows the music's pace: a slow measure made of the beat
///     rate and of how much low-end hitting there is, so a slow track drifts and a fast one runs. Hits push
///     the flow forward out of a budget that fills with time, so the push per second is bounded whatever
///     number of lights the analyser finds.
///   - Vocal & melodic mids smoothly illuminate the inner cloud billows between beats.
///   - Heavy kicks ignite localized internal thunder blooms in alternating sky zones.
///   - Snares & claps send sharp, drier discharges across nearby cloud ridges.
///   - Drops send a wave of light through neighbouring layers.
nonisolated struct WaveSmoother {
    /// Both clocks wrap here. Shader clock factors are multiples of 0.001 so this period is seamless.
    static let period = 2000 * Double.pi
    static let idleIntensity: Float = 0.50

    /// Stratified storm sky zones (x in -0.75...0.75, y in -0.35...0.22) so consecutive
    /// thunder blooms naturally wander across the cloud deck instead of flashing in one spot.
    private static let thunderZones: [SIMD2<Float>] = [
        SIMD2(-0.48, -0.14),
        SIMD2( 0.44, -0.06),
        SIMD2(-0.18, -0.22),
        SIMD2( 0.56, -0.20),
        SIMD2(-0.56,  0.04),
        SIMD2( 0.16, -0.16),
        SIMD2(-0.32,  0.06),
        SIMD2( 0.34,  0.05),
    ]

    private static let ridgeZones: [SIMD2<Float>] = [
        SIMD2( 0.36, -0.18),
        SIMD2(-0.42, -0.08),
        SIMD2( 0.12, -0.24),
        SIMD2(-0.52, -0.22),
        SIMD2( 0.54,  0.02),
        SIMD2(-0.14, -0.10),
    ]

    private(set) var time: Double = 0
    private(set) var flow: Double = 0
    private(set) var bands = SIMD4<Float>.zero
    private(set) var punch: Float = 0
    private(set) var sparkle: Float = 0
    private(set) var energy: Float = 0
    private(set) var sway: Float = 0
    private(set) var melody: Float = 0
    private(set) var tension: Float = 0
    /// The weight of the low end, eased for light (fast: follows each bass note) and for motion (slow).
    private(set) var heft: Float = 0
    private(set) var heftSlow: Float = 0
    private var bassGap: Float?
    private(set) var recess: Float = 0
    // Audio drives velocity. Travel survives the decay of a hit, pauses and still frames.
    private var impulse = SIMD2<Float>.zero
    private var current = SIMD2<Float>.zero
    private var undertow = SIMD2<Float>.zero
    private var travel = SIMD4<Double>.zero
    // Amount of edge travel still to be carried through the paint (left, right, forward).
    private var inkLag = SIMD3<Float>.zero
    private var dye = SIMD4<Float>.zero
    private var followUp: Float = 0
    /// Strength of the newest big light before the weight of its sound was added, while that sound still grows.
    private var thunderBase: Float = 0
    private(set) var beatConfidence: Float = 0
    private(set) var beatPeriod: Float = 0.50
    private(set) var beatCos: Float = 0
    private(set) var intensity: Float = WaveSmoother.idleIntensity
    private(set) var colors: [SIMD3<Float>] = []
    private(set) var touchAmount: Float = 0

    // Active storm-light events.
    private(set) var thunder0 = SIMD4<Float>(0, 0, 100, 0)
    private(set) var thunder1 = SIMD4<Float>(0, 0, 100, 0)
    private(set) var thunder2 = SIMD4<Float>(0, 0, 100, 0)
    private(set) var ridge0 = SIMD4<Float>(0, 0, 100, 0)
    private(set) var ridge1 = SIMD4<Float>(0, 0, 100, 0)
    private var ridgeEdge = SIMD4<Float>.zero
    private(set) var bolt = SIMD4<Float>(0, 0, 100, 0)

    var touchPoint = CGPoint.zero
    var touchTarget: Float = 0

    /// How the flow is driven. `cruise`: the speed is mostly a steady cruise scaled by the pace, hits add a
    /// modest push. `steps`: most of the travel is handed out by the hits themselves and arrives over the gap
    /// to the next one, with a slow drift underneath. `glide`: pace-scaled cruise only, hits do not push.
    /// `legacy`: the events build's flow (pace-blind, every light pushes), kept for comparison in the lab.
    enum FlowStyle { case cruise, steps, glide, legacy }
    #if WAVE_LAB
    /// Lab switch: YM_FLOW = a (cruise) | b (steps) | c (glide) | old (legacy). YM_PACE_GAIN = exponent on the pace.
    static let flowStyle: FlowStyle = {
        switch ProcessInfo.processInfo.environment["YM_FLOW"] ?? "" {
        case "a": return .cruise
        case "b": return .steps
        case "c": return .glide
        case "old": return .legacy
        default: return defaultFlowStyle
        }
    }()
    static let paceGain: Float = Float(ProcessInfo.processInfo.environment["YM_PACE_GAIN"] ?? "") ?? defaultPaceGain
    #else
    static let flowStyle = defaultFlowStyle
    static let paceGain = defaultPaceGain
    #endif
    /// How strongly the speed follows the pace: speed is proportional to pace to this power. The pace of real
    /// tracks only spans about 0.7...1.3, which at 1 is a difference the eye hardly sees.
    static let defaultPaceGain: Float = 1.5
    static let defaultFlowStyle = FlowStyle.cruise
    /// How much a heavy low end adds: to the size of a hit's light, to the glow of the clouds, to the push.
    #if WAVE_LAB
    static let heftGain: Float = Float(ProcessInfo.processInfo.environment["YM_HEFT"] ?? "") ?? 1
    #else
    static let heftGain: Float = 1
    #endif

    // Internal dynamics state.
    /// Push speed of the flow, eased twice so that it starts on the hit without a step (never negative).
    private var surge: Float = 0
    private var surgeLead: Float = 0
    /// Legacy flow only.
    private var surgeTarget: Float = 0
    /// Push the hits have claimed and the flow has not yet travelled, in seconds of push.
    private var pushDebt: Float = 0
    /// Push no hit has claimed yet, in seconds; fills with time up to a little over one gap between hits.
    private var pushBudget: Float = 0.5
    /// Eased gap between low hits (s) and their eased strength: together "how much hitting per second",
    /// counted only while hits keep coming, so a break holds the last value instead of reading zero.
    private var hitGap: Float = 0.5
    private var hitWeight: Float = 1
    /// The beat rate folded into the octave around 120 BPM (log2 Hz): where the fold stands, and eased.
    private var pulseFold: Float = 1
    private var pulseLog: Float = 1
    /// The pace of the music, 1 = a 120 BPM track with two full low hits a second. Eased over seconds and held
    /// through breaks, seeks and track changes: it scales speed, so it must never step.
    private(set) var pace: Float = 1
    private var prevDrop: Float = 0
    private var sinceThunder: Float = 1
    private var lastLowHitAt: Double = -1
    private var lastMidHitAt: Double = -1
    private var sinceRidge: Float = 1
    private var sinceBolt: Float = 10
    private var thunderSlot = 0
    private var thunderZoneIdx = 0
    private var ridgeSlot = 0
    private var ridgeZoneIdx = 0

    /// Nothing left to animate once playback has stopped: the next frame would look the same.
    var isAtRest: Bool {
        let minAge = min(min(thunder0.z, thunder1.z), min(thunder2.z, min(ridge0.z, min(ridge1.z, bolt.z))))
        return abs(intensity - Self.idleIntensity) < 0.004
            && energy < 0.004 && punch < 0.004 && sparkle < 0.004 && melody < 0.004
            && heft < 0.004 && sway < 0.01 && surge < 0.004 && surgeLead < 0.004 && pushDebt < 0.004 && bands.max() < 0.004
            && minAge > 2.2 && touchAmount < 0.004 && touchTarget == 0
            && current.max() < 0.004 && undertow.max() < 0.004 && inkLag.max() < 0.004
            && dye.max() < 0.004 && recess < 0.004
    }

    /// A still frame: no cross-fade, no music. The clocks stay where they are so a still
    /// continues the picture that was on screen.
    mutating func snap(palette: [SIMD3<Float>], isPlaying: Bool) {
        colors = palette
        intensity = isPlaying ? 1 : Self.idleIntensity
        energy = isPlaying ? 0.45 : 0
        melody = isPlaying ? 0.35 : 0
        tension = 0
        heft = 0
        heftSlow = 0
        bassGap = nil
        recess = 0
        dye = .zero
        impulse = .zero
        current = .zero
        undertow = .zero
        followUp = 0
        sinceThunder = 1
        thunderBase = 0
        lastLowHitAt = -1
        bands = .zero
        sway = 0
        punch = 0
        sparkle = 0
        surge = 0
        surgeLead = 0
        surgeTarget = 0
        pushDebt = 0
        beatConfidence = 0
        beatCos = 0
        thunder0 = SIMD4(0, 0, 100, 0)
        thunder1 = SIMD4(0, 0, 100, 0)
        thunder2 = SIMD4(0, 0, 100, 0)
        ridge0 = SIMD4(0, 0, 100, 0)
        ridge1 = SIMD4(0, 0, 100, 0)
        ridgeEdge = .zero
        sinceRidge = 1
        lastMidHitAt = -1
        bolt = SIMD4(0, 0, 100, 0)
        sinceBolt = 10
        prevDrop = 0
        touchAmount = 0
    }

    mutating func step(dt rawDt: Double, frame: SpectrumFrame, isPlaying: Bool, palette: [SIMD3<Float>]) {
        let dt = Float(min(max(rawDt, 0), 0.1))
        @inline(__always) func k(_ rate: Float) -> Float { 1 - exp(-rate * dt) }
        let f = isPlaying ? frame : .zero

        // Track beat period smoothly (clamped to 67...188 BPM -> 0.32...0.90 s).
        if f.tempoHz > 0.5 {
            let targetPeriod = min(max(1.0 / f.tempoHz, 0.32), 0.90)
            beatPeriod += (targetPeriod - beatPeriod) * k(3.0)
        }
        beatConfidence += (f.beatConfidence - beatConfidence) * k(f.beatConfidence > beatConfidence ? 2.5 : 1.2)

        // Pace, part 1: the beat rate folded into one octave (the fold `SpectrumFrame.pulseHz` uses), eased here
        // so that a restart of the analyser (seek, new track: no tempo for a few seconds) holds the value
        // instead of visiting 120 BPM. The fold starts afresh after a restart, so a track gets the same octave
        // whatever played before it.
        if f.tempoHz > 0.5 {
            var target = log2f(f.tempoHz)
            target += (pulseFold - target).rounded()
            while target < log2f(72.0 / 60.0) { target += 1 }
            while target > log2f(176.0 / 60.0) { target -= 1 }
            pulseFold = target
            pulseLog += (target - pulseLog) * k(0.5)
        } else {
            pulseFold = 1
        }
        // The push budget fills with time, up to a little over one usual gap between hits.
        let usualGap = min(max(hitGap, 0.25), 1.2)
        pushBudget = min(pushBudget + dt, 1.25 * usualGap)

        // Smooth bands: responsive attack, silky release.
        let rising = f.bands .> bands
        let attack = SIMD4<Float>(repeating: k(14)), decay = SIMD4<Float>(repeating: k(3.8))
        bands += (f.bands - bands) * attack.replacing(with: decay, where: .!rising)

        energy += (f.level - energy) * k(f.level > energy ? 2.8 : 0.95)
        sway += (f.bands.x - sway) * k(f.bands.x > sway ? 3.5 : 1.3)
        let rawMelody = 0.56 * bands.y + 0.44 * bands.z
        melody += (rawMelody - melody) * k(rawMelody > melody ? 6.5 : 2.2)
        // Feed colour into the wet edge. Each layer picks it up from its neighbour,
        // so when a phrase ends the remaining dye still travels into the cloud.
        let tone = min(max((f.sustainedTone - 0.10) / 0.62, 0), 1)
        let transfer = k(1 / min(0.19, max(0.11, beatPeriod * 0.31)))
        dye.x += (tone - dye.x) * k(11)
        dye.y += (dye.x - dye.y) * transfer
        dye.z += (dye.y - dye.z) * transfer
        dye.w += (dye.z - dye.w) * transfer
        tension += (f.tension - tension) * k(f.tension > tension ? 2.6 : 1.1)
        let heftNow = f.heft * Self.heftGain
        heft += (heftNow - heft) * k(heftNow > heft ? 16 : 3.2)
        heftSlow += (heftNow - heftSlow) * k(heftNow > heftSlow ? 2.2 : 0.8)
        // A break needs a bass line to recede from. Leave intros and the
        // spaces between regular kicks alone. Ease back out on long outros.
        if !isPlaying {
            bassGap = nil
        } else if heftNow > 0.36 {
            bassGap = 0
        } else if let gap = bassGap {
            bassGap = gap < 12 ? gap + dt : nil
        }
        let inBreak = (bassGap ?? 0) > max(1.25, 2.5 * beatPeriod)
        recess += ((inBreak ? 1 : 0) - recess) * k(inBreak ? 1.5 : (bassGap == nil ? 1.2 : 6))

        // Tempo-locked gentle cloud sway (-1...1, only active when beat is confident).
        let targetBeatCos = cosf(f.beatPhase * 2 * Float.pi) * beatConfidence
        beatCos += (targetBeatCos - beatCos) * k(10)

        // Elastic BPM-paced punch (releases cleanly before the next beat at any tempo!).
        let leadKick = f.kick * f.kick.squareRoot()
        let punchRelease = 2.6 / beatPeriod
        punch += (leadKick - punch) * k(leadKick > punch ? 28 : punchRelease)
        sparkle += (f.snap - sparkle) * k(f.snap > sparkle ? 26 : 8.5)

        // Advance active storm event ages.
        thunder0.z = min(thunder0.z + dt, 100)
        thunder1.z = min(thunder1.z + dt, 100)
        thunder2.z = min(thunder2.z + dt, 100)
        ridge0.z = min(ridge0.z + dt, 100)
        ridge1.z = min(ridge1.z + dt, 100)
        bolt.z = min(bolt.z + dt, 100)
        sinceThunder += dt
        sinceRidge += dt
        sinceBolt += dt
        followUp *= exp(-dt * 22)

        // --- 1. LOW HIT -> LOCALIZED INTERNAL THUNDER BLOOM + ELASTIC FLOW SURGE ---
        // The analyser decides which hits get a light, how strong, and keeps them at least 0.095 s apart. A
        // hit stays readable for a few frames (`lowHit` with its time `lowHitAt`); one light per hit time. A new
        // light takes the slot whose light has faded most, so a faint one does not cut a bright one short.
        if f.lowHit > 0.02, f.lowHitAt != lastLowHitAt, sinceThunder >= 0.07 {
            let previousLowHitAt = lastLowHitAt
            lastLowHitAt = f.lowHitAt
            let fade = 2.75 / max(beatPeriod, 0.30)
            var slot = 0
            var faintest = Float.infinity
            for i in 0..<3 {
                let th = getThunder(i)
                let now = th.w * exp(-th.z * fade)
                if now < faintest { faintest = now; slot = i }
            }
            thunderSlot = slot
            thunderZoneIdx = (thunderZoneIdx + 1) % Self.thunderZones.count
            let z = Self.thunderZones[thunderZoneIdx]
            // Tiny deterministic drift so the exact same pixel isn't reused over long sessions.
            let jitter = SIMD2<Float>(sinf(Float(time) * 1.7) * 0.06, cosf(Float(time) * 1.3) * 0.04)
            thunderBase = f.lowHit
            setThunder(slot, SIMD4<Float>(z.x + jitter.x, z.y + jitter.y, 0, f.lowHit * (1 + 0.6 * heftNow)))
            // Give a second stroke its own edge while the earlier bloom is still bright.
            // Use audio timestamps so the same pair is accented at 30 and 60 fps.
            let gap = Float(f.lowHitAt - previousLowHitAt)
            let close = gap > 0 && sinceThunder < 0.26 ? min(max((0.225 - gap) / 0.095, 0), 1) : 0
            followUp = close * f.lowHit
            let side = z.x < 0 ? 0 : 1
            impulse[side] = max(impulse[side], f.lowHit * (0.84 + 0.28 * close))
            if Self.flowStyle == .legacy {
                surgeTarget = min(surgeTarget + 0.92 * f.lowHit * f.lowHit.squareRoot(), 1.85)
            } else {
                // Pace, part 2: how much low-end hitting there is. Gaps longer than a break do not count, nor do
                // the hits of an analyser that has only just (re)started and has no tempo yet: its first
                // seconds find fewer and fainter hits than the same music gets later.
                if sinceThunder < 2.4, f.tempoHz > 0.5 {
                    hitGap += (sinceThunder - hitGap) / 8
                    hitWeight += (f.lowHit - hitWeight) / 8
                }
                claimPush(f.lowHit * f.lowHit.squareRoot())
            }
            sinceThunder = 0
        } else if sinceThunder < 0.09 {
            // The weight of a hit arrives over its first frames (the sub swells after the attack): the light
            // of a heavy hit grows with it, it never shrinks.
            var th = getThunder(thunderSlot)
            th.w = max(th.w, thunderBase * (1 + 0.6 * heftNow))
            setThunder(thunderSlot, th)
        }

        if followUp > 0.01 {
            // Fade only the older lights, progressively, as the new stroke takes over.
            let fade = exp(-(14.0 / 22.0) * followUp * k(22))
            for i in 0..<3 where i != thunderSlot {
                var th = getThunder(i)
                th.w *= fade
                setThunder(i, th)
            }
        }
        // A kick gives one fold momentum. A held sub keeps both moving. Integrate the
        // eased speeds, so releasing either sound cannot pull a fold back to its origin.
        let impulseDecay = exp(-dt * 11)
        let drive = SIMD2(repeating: 1.28 * heft * heft) + impulse * ((3.8 + 1.8 * heft) * impulseDecay.squareRoot())
        impulse *= impulseDecay
        current += (drive - current) * k(36)
        undertow += (current - undertow) * k(5)
        let rates = SIMD4(current.x, current.y, 0.73 * undertow.x, 0.73 * undertow.y)
        travel += SIMD4<Double>(rates) * Double(dt)
        // Only periodic functions of these angles are used by the shader.
        for i in 0..<4 where travel[i] >= 2 * Double.pi { travel[i] -= 2 * Double.pi }

        // --- 2. MID HIT -> CRISP RIDGE DISCHARGE ---
        if f.midHit > 0.02, f.midHitAt != lastMidHitAt, sinceRidge >= 0.07 {
            lastMidHitAt = f.midHitAt
            ridgeSlot = ridge0.w * exp(-ridge0.z * 13.5) <= ridge1.w * exp(-ridge1.z * 13.5) ? 0 : 1
            ridgeZoneIdx = (ridgeZoneIdx + 1) % Self.ridgeZones.count
            let z = Self.ridgeZones[ridgeZoneIdx]
            let ev = SIMD4<Float>(z.x, z.y, 0, f.midHit)
            if ridgeSlot == 0 { ridge0 = ev } else { ridge1 = ev }
            ridgeEdge[ridgeSlot] = f.snap
            // Subtle nimble nudge on sharp snares.
            if Self.flowStyle == .legacy {
                surgeTarget = min(surgeTarget + 0.22 * f.midHit, 1.8)
            } else {
                claimPush(0.22 * f.midHit)
            }
            sinceRidge = 0
        } else if sinceRidge < 0.05 {
            // The high transient can peak a couple of analysis hops after the mid hit.
            // Latch it only for this stroke. A later hat cannot relight an older ridge.
            ridgeEdge[ridgeSlot] = max(ridgeEdge[ridgeSlot], f.snap)
        }

        // --- 3. SECTION CHANGE -> ROLLING WAVE ---
        if f.drop > 0.45, f.drop > prevDrop + 0.06, sinceBolt > 1.0 {
            // Start the reveal inside the very fold that caught this kick.
            let origin = getThunder(thunderSlot)
            bolt = SIMD4(origin.x, origin.y, 0, f.drop)
            if Self.flowStyle == .legacy {
                surgeTarget = min(surgeTarget + 0.95 * f.drop, 2.1)
            } else {
                // The wave is rare (a second apart at least) and comes with a main hit that has already taken
                // the budget: it gets a push of its own.
                pushDebt += 0.2 * f.drop
            }
            sinceBolt = 0
        }
        prevDrop = f.drop

        // Lively forward fluid momentum on beats: strictly >= 0 so marbled paint & clouds
        // surge forward with viscous weight on every kick and never recoil backward.
        let baseSpeed: Float
        if Self.flowStyle == .legacy {
            let surgeDecay = 2.6 / beatPeriod
            surge += (surgeTarget - surge) * k(20)
            surgeTarget -= surgeTarget * k(surgeDecay)
            // Fluid cruising speed: calm when paused/quiet, actively churning & flowing in loud drops.
            baseSpeed = isPlaying ? (0.30 + 0.50 * energy + 0.14 * melody) : 0.12
        } else {
            // Pace: geometric mean of the folded beat rate (against 2 Hz) and of the low hits' summed strength
            // per second (against 2). Neither alone tells a slowed track from a fast one.
            let hitRate = hitWeight / min(max(hitGap, 0.12), 2.4)
            let paceNow = min(max((powf(2, pulseLog) / 2 * hitRate / 2).squareRoot(), 0.5), 1.5)
            pace += (paceNow - pace) * k(0.5)
            let p = Self.paceGain == 1 ? pace : powf(pace, Self.paceGain)

            // What the hits have claimed is paid out as travel: at once on the hit, eased in, and mostly
            // delivered before the next hit is due.
            // The release is tied to the usual gap, so the peak speed of a push does not depend on the tempo.
            let pushSpeed: Float, attack: Float
            switch Self.flowStyle {
            case .steps: pushSpeed = 0.75; attack = 24
            case .glide: pushSpeed = 0; attack = 30
            default: pushSpeed = 0.34; attack = 44
            }
            // Spend more of a stroke near its attack. Leave the distance budget and
            // the wind between hits alone, especially on slow tracks.
            let release: Float = Self.flowStyle == .cruise ? 4.4 : 2.6
            let paid = pushDebt * k(release / usualGap)
            pushDebt -= paid
            // A heavy low end lifts the push of a slow or medium track up to that of a slightly brisk one; a
            // fast track already pushes harder than that and gets nothing on top.
            let pushScale = min(p * (1 + 0.9 * heftSlow), max(p, 1.15))
            let surgeNow = dt > 0 ? paid / dt * pushSpeed * pushScale : 0
            surgeLead += (surgeNow - surgeLead) * k(attack)
            surge += (surgeLead - surge) * k(attack)

            // Cruising speed: calm when paused / quiet, livelier in loud passages; never zero, never backward.
            switch Self.flowStyle {
            case .steps: baseSpeed = isPlaying ? (0.20 + 0.12 * energy) : 0.12
            case .glide: baseSpeed = isPlaying ? p * (0.32 + 0.92 * energy + 0.20 * melody) : 0.12
            default: baseSpeed = isPlaying ? p * (0.33 + 0.45 * energy + 0.13 * melody) : 0.12
            }
        }
        flow = (flow + Double(dt * (baseSpeed + surge))).truncatingRemainder(dividingBy: Self.period)
        // The rim moves first. Pass the same distance to the dye over part of a beat,
        // with more inertia under sustained bass. Only the push lags, not the steady wind.
        // Each frame releases a fraction of positive travel, so neither layer recoils.
        let dragTime = min(0.26, max(0.10, beatPeriod * 0.30 + 0.07 * heftSlow))
        inkLag = (inkLag + SIMD3(current.x, current.y, surge) * dt) * exp(-dt / dragTime)
        time = (time + Double(dt) * (isPlaying ? 1.0 : 0.45)).truncatingRemainder(dividingBy: Self.period)

        intensity += ((isPlaying ? 1 : Self.idleIntensity) - intensity) * k(2.2)

        // ~1 s palette cross-fade.
        if colors.count != palette.count { colors = palette }
        for i in colors.indices { colors[i] += (palette[i] - colors[i]) * k(3.3) }

        // Spring-ish touch: quick in, soft decay out.
        touchAmount += (touchTarget - touchAmount) * k(touchTarget > touchAmount ? 10 : 2.5)
    }

    var uniforms: WaveUniforms {
        var u = WaveUniforms()
        u.bands = bands
        u.pulse = SIMD4(punch, sparkle, energy, sway)
        u.music = SIMD4(melody, tension, beatConfidence, beatPeriod)
        u.fluid = SIMD4<Float>(travel)
        u.ink = SIMD4(u.fluid.x - inkLag.x, u.fluid.y - inkLag.y, Float(flow) - inkLag.z, recess)
        u.dye = dye
        u.thunder0 = thunder0
        u.thunder1 = thunder1
        u.thunder2 = thunder2
        u.ridge0 = ridge0
        u.ridge1 = ridge1
        u.ridgeEdge = ridgeEdge
        u.bolt = bolt
        if colors.count == 4 {
            u.lab0 = waveOKLab(colors[0])
            u.lab1 = waveOKLab(colors[1])
            u.lab2 = waveOKLab(colors[2])
            u.lab3 = waveOKLab(colors[3])
        }
        u.clocks = SIMD4(Float(time), Float(flow), touchAmount, intensity)
        u.misc = SIMD4(1, beatCos, heft, followUp)
        return u
    }

    private func getThunder(_ i: Int) -> SIMD4<Float> {
        i == 0 ? thunder0 : (i == 1 ? thunder1 : thunder2)
    }

    private mutating func setThunder(_ i: Int, _ v: SIMD4<Float>) {
        if i == 0 { thunder0 = v } else if i == 1 { thunder1 = v } else { thunder2 = v }
    }

    /// A hit takes its share of the push that has built up since the hits before it: a full hit takes all of
    /// it, a faint one a little. Two hits 110 ms apart therefore travel as far as one plus 110 ms' worth, and
    /// the push per second cannot exceed one second's worth however many lights there are.
    private mutating func claimPush(_ weight: Float) {
        let claimed = min(max(weight, 0), 1) * pushBudget
        pushBudget -= claimed
        pushDebt += claimed
    }

}

/// sRGB (gamma-encoded) -> OKLab, done on the CPU for the 4 palette entries instead of per pixel.
nonisolated func waveOKLab(_ c: SIMD3<Float>) -> SIMD4<Float> {
    func lin(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
    let r = lin(c.x), g = lin(c.y), b = lin(c.z)
    let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
    let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
    let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
    return SIMD4(0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
                 0)
}
