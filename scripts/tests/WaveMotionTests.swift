// From the repo root, build this standalone check with
// swiftc -O scripts/tests/WaveMotionTests.swift ios/YaMusic/Core/Audio/{SpectrumAnalyzer,SpectrumSource,PlayheadClock}.swift \
//   ios/YaMusic/UI/Components/WaveDynamics.swift mac/YaMusicMac/Player/WaveTransition.swift -o /tmp/wave-motion && /tmp/wave-motion
import CoreAudio
import Foundation

@main
enum WaveMotionTests {
    static func main() {
        for fps in [15, 30, 60, 120] {
            checkTransition(fps: fps)
            run(fps: fps)
            checkRidgeLight(fps: fps)
            checkPigment(fps: fps)
            checkBassBreak(fps: fps)
            for rate in [44100, 48000] {
                checkKickRoll(rate: rate, fps: fps, roll: true)
                checkKickRoll(rate: rate, fps: fps, roll: false)
            }
            print("Wave motion passed at \(fps) fps")
        }
    }

    // Three swept kicks 91.5 ms apart, or one kick followed by a swelling sub.
    // Go through the real FFT, timeline and renderer state at several display phases.
    static func checkKickRoll(rate: Int, fps: Int, roll: Bool) {
        let source = SpectrumSource()
        source.beginWatching()
        let analyzer = SpectrumAnalyzer(source: source)
        analyzer.configure(AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1,
            mBitsPerChannel: 32, mReserved: 0))
        var samples = [Float](repeating: 0, count: rate * 2)
        for i in samples.indices {
            let t = max(0, Double(i) / Double(rate) - 0.61)
            let age = roll ? t - min(2, floor(t / 0.0915)) * 0.0915 : t
            let cycles = 52 * age + 2.6 * (1 - exp(-age / 0.022))
            let kick = sin(2 * .pi * cycles) * min(1, max(0, (0.09 - age) / 0.027))
            let sub = sin(2 * .pi * 52 * t) * min(1, max(0, (t - 0.079) / 0.018))
            samples[i] = Float(kick + (roll ? 0 : 0.86 * sub))
        }
        samples.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            analyzer.process(&list, frames: rate * 2, mediaStart: 0, mediaDuration: 2)
        }
        for phase in [0.0, 0.25, 0.5, 0.75] {
            var motion = WaveSmoother()
            var strikes = [Double]()
            for i in 0..<(fps * 2) {
                let frame = source.frame(at: (Double(i) + phase) / Double(fps))
                motion.step(dt: 1 / Double(fps), frame: frame, isPlaying: true, palette: [])
                for light in [motion.thunder0, motion.thunder1, motion.thunder2] where light.z == 0 && light.w > 0 {
                    strikes.append(frame.lowHitAt)
                }
            }
            precondition(strikes.count == (roll ? 3 : 1), "Unexpected kicks at \(rate) Hz, \(fps) fps: \(strikes)")
            for (i, onset) in strikes.enumerated() {
                precondition(abs(onset - (0.61 + Double(i) * 0.0915)) < 0.025)
            }
        }
    }

    static func checkTransition(fps: Int) {
        // Off-centre window, clipped above the display, with a different aspect from the display.
        let home = CGRect(x: 0.32, y: -0.06, width: 0.48, height: 0.57)
        var enter = WaveTransition(home: home, duration: 0.48, from: 0, to: 1)
        precondition(enter.progress(at: 100) == 0)  // still waiting for the first drawable
        enter.start = 100
        let exit = WaveTransition(home: home, start: 101, duration: 0.38, from: 1, to: 0)
        func frame(_ move: WaveTransition, _ time: Double) -> WaveUniforms {
            var u = WaveUniforms()
            u.view = SIMD4(1600, 900, 0, 0)
            move.apply(to: &u, at: time)
            return u
        }
        let first = frame(enter, 100)
        precondition(abs(first.view.x - 768) < 0.001 && abs(first.view.y - 513) < 0.001)
        precondition(abs(first.framing.y * first.view.y - 512) < 0.001)
        precondition(abs(first.framing.x * first.view.y + 54) < 0.001)
        let full = frame(enter, 101)
        precondition(full.view == SIMD4(1600, 900, 0, 0) && full.framing == SIMD4(0.15, 0, 0, 0))
        precondition(frame(exit, 102).framing == first.framing)
        var last: CGFloat = 0
        for i in 0...fps {
            let time = 100 + Double(i) / Double(fps)
            let p = enter.progress(at: time)
            precondition(p >= last && p <= 1)
            last = p
            let reverse = WaveTransition(home: home, start: time, duration: 0.38, from: p, to: 0)
            let a = frame(enter, time), b = frame(reverse, time)
            precondition(a.view == b.view && a.framing == b.framing, "Escape must not jump")
        }
    }

    static func checkBassBreak(fps: Int) {
        var motion = WaveSmoother()
        func step(_ bass: Float = 0, drop: Bool = false) {
            var frame = SpectrumFrame.zero
            frame.heft = bass
            frame.tempoHz = 2
            if drop {
                frame.lowHitAt = 10
                frame.lowHit = 1
                frame.drop = 1
            }
            motion.step(dt: 1.0 / Double(fps), frame: frame, isPlaying: true, palette: [])
        }
        // A bassless intro and ordinary spaces between kicks stay unchanged.
        for _ in 0..<(4 * fps) { step() }
        precondition(motion.uniforms.ink.w == 0)
        for i in 0..<(4 * fps) { step(i % fps == 0 ? 1 : 0) }
        precondition(motion.uniforms.ink.w == 0)
        for _ in 0..<(2 * fps) { step() }
        let shadow = motion.uniforms.ink.w
        precondition(shadow > 0.85)
        var paused = motion
        for _ in 0..<(6 * fps) {
            paused.step(dt: 1.0 / Double(fps), frame: .zero, isPlaying: false, palette: [])
        }
        precondition(paused.isAtRest)
        step(1, drop: true)
        let onset = motion.uniforms
        precondition(onset.ink.w < shadow && onset.ink.w > 0.5)
        precondition(onset.bolt.w == 1 && onset.bolt.z == 0)
        precondition(onset.bolt.x == onset.thunder0.x && onset.bolt.y == onset.thunder0.y)
        for _ in 0..<fps { step(1) }
        precondition(motion.uniforms.ink.w < 0.004)
        for _ in 0..<(3 * fps) { step() }
        motion.snap(palette: [], isPlaying: false)
        precondition(motion.uniforms.ink.w == 0 && motion.uniforms.bolt.w == 0)
    }

    static func checkPigment(fps: Int) {
        var motion = WaveSmoother()
        var frame = SpectrumFrame.zero
        let dt = 1.0 / Double(fps)
        func step(_ tone: Float) {
            frame.sustainedTone = tone
            motion.step(dt: dt, frame: frame, isPlaying: true, palette: [])
        }
        step(1)
        let start = motion.uniforms.dye
        precondition(start.x > start.y && start.y > start.z && start.z > start.w)
        for _ in 0..<fps { step(1) }
        for _ in 0..<(fps / 5) { step(0) }
        let tail = motion.uniforms.dye
        precondition(tail.x < 0.2 && tail.w > 0.65)
        for _ in 0..<(3 * fps) { step(0) }
        precondition(motion.uniforms.dye.max() < 0.004)
        step(1)
        motion.snap(palette: [], isPlaying: false)
        precondition(motion.uniforms.dye == .zero)
    }

    static func checkRidgeLight(fps: Int) {
        var motion = WaveSmoother()
        let dt = 1.0 / Double(fps)
        func step(mid: Double? = nil, snap: Float = 0) {
            var frame = SpectrumFrame.zero
            if let mid {
                frame.midHitAt = mid
                frame.midHit = 1
            }
            frame.snap = snap
            motion.step(dt: dt, frame: frame, isPlaying: true, palette: [])
        }
        step(mid: 1, snap: 0.35)
        let slot = motion.ridge0.w > 0 ? 0 : 1
        step(snap: 0.8)
        let peak: Float = dt < 0.05 ? 0.8 : 0.35
        precondition(motion.uniforms.ridgeEdge[slot] == peak)
        for _ in 0..<Int(ceil(0.08 / dt)) { step() }
        step(snap: 1)
        precondition(motion.uniforms.ridgeEdge[slot] == peak)
        step(mid: 1.2)
        precondition(motion.uniforms.ridgeEdge[1 - slot] == 0)
        precondition(motion.uniforms.ridgeEdge[slot] == peak)
        motion.snap(palette: [], isPlaying: false)
        precondition(motion.uniforms.ridgeEdge == .zero)
    }

    static func run(fps: Int) {
        var motion = WaveSmoother()
        let dt = 1.0 / Double(fps)
        func step(hit: Double? = nil, sub: Float = 0, playing: Bool = true) {
            var frame = SpectrumFrame.zero
            frame.heft = sub
            if let hit {
                frame.lowHitAt = hit
                frame.lowHit = 1
            }
            let before = motion.uniforms
            motion.step(dt: dt, frame: frame, isPlaying: playing, palette: [])
            let after = motion.uniforms
            // A swirl may turn in either direction. Neither transport clock may rewind.
            func check(_ delta: Float, period: Float) {
                let advance = delta < -period / 2 ? delta + period : delta
                precondition(advance >= -0.00001 && advance < Float(8 * dt))
            }
            for i in 0..<4 {
                check(after.fluid[i] - before.fluid[i], period: 2 * .pi)
            }
            for i in 0..<3 {
                check(after.ink[i] - before.ink[i], period: i == 2 ? Float(WaveSmoother.period) : 2 * .pi)
            }
        }

        // One stroke, then silence. The paint catches up without losing the displacement.
        step(hit: 1)
        let first = motion.uniforms
        let side = first.fluid.x > first.fluid.y ? 0 : 1
        precondition(first.ink[side] > 0 && first.ink[side] < first.fluid[side])
        for _ in 0..<(fps * 4) { step() }
        let settled = motion.uniforms
        precondition(settled.fluid[side] > first.fluid[side])
        precondition(abs(settled.ink[side] - settled.fluid[side]) < 0.0001)

        // Exercise phase wraps under dense percussion, then pause and draw a still.
        for i in 0..<(fps * 30) {
            step(hit: 5 + floor(Double(i) * dt * 9) / 9, sub: 1)
        }
        for _ in 0..<(fps * 6) { step(playing: false) }
        precondition(motion.isAtRest)
        let paused = motion.uniforms
        motion.snap(palette: [], isPlaying: false)
        precondition(motion.uniforms.fluid == paused.fluid && motion.uniforms.ink == paused.ink)
    }
}
