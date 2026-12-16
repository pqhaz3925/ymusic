import AudioToolbox
import Foundation
import Synchronization
import os

nonisolated struct EQBand: Codable, Equatable, Sendable {
    var frequency: Double
    var gainDB: Double = 0
    var q: Double = 1
}

/// Fixed-size, value-only data shared with the audio renderer. No array storage
/// to retain or release when replacing presets on a playing track.
nonisolated struct DSPParameters: Sendable {
    var bands = InlineArray<5, EQBand>(repeating: EQBand(frequency: 100))
    var preampDB: Double = 0
    var bassDB: Double = 0
    var targetLUFS: Double?
    fileprivate var revision: UInt64 = 0

    /// A single gain for the whole song. Don't boost without a valid true peak,
    /// and keep one dB of headroom even on a quiet but very dynamic recording.
    func normalizationDB(integrated: Double?, peak: Double?) -> Double? {
        guard let targetLUFS, let integrated, (-70.0..<0).contains(integrated) else { return nil }
        let limit = peak.flatMap { (-80...12).contains($0) ? -1 - $0 : nil } ?? 0
        return min(targetLUFS - integrated, limit, 9)
    }
}

/// One writer (UI), multiple independent readers (the current and queued items).
/// A busy writer only delays applying new settings until the next audio buffer.
nonisolated final class DSPControl: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: DSPParameters())
    private let revision = Atomic<UInt64>(0)

    func publish(_ parameters: DSPParameters) {
        state.withLock { state in
            let next = state.revision &+ 1
            state = parameters
            state.revision = next
            revision.store(next, ordering: .releasing)
        }
    }

    // Prime the processor before playback, on the caller's thread. Even two
    // simultaneous first callbacks always have an initial configuration.
    fileprivate func initial() -> DSPParameters { state.withLock { $0 } }

    fileprivate func update(since previous: UInt64) -> DSPParameters? {
        guard revision.load(ordering: .acquiring) != previous else { return nil }
        return state.withLockIfAvailable { $0 }
    }
}

private typealias Sample = SIMD2<Double>

/// Transposed direct form II. The two lanes are independent channels, not a downmix.
private nonisolated struct Biquad {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    var z1 = Sample.zero, z2 = Sample.zero

    init() {}

    init(_ band: EQBand, rate: Double, lowShelf: Bool = false) {
        let w = 2 * Double.pi * min(max(band.frequency, 20), 0.47 * rate) / rate
        let amplitude = pow(10, min(12, max(-12, band.gainDB)) / 40)
        let c = cos(w)
        let a0: Double
        if lowShelf {
            let p = amplitude + 1, m = amplitude - 1
            let beta = sqrt(2 * amplitude) * sin(w)
            b0 = amplitude * (p - m * c + beta)
            b1 = 2 * amplitude * (m - p * c)
            b2 = amplitude * (p - m * c - beta)
            a0 = p + m * c + beta
            a1 = -2 * (m + p * c)
            a2 = p + m * c - beta
        } else {
            let alpha = sin(w) / (2 * min(10, max(0.2, band.q)))
            b0 = 1 + alpha * amplitude
            b1 = -2 * c
            b2 = 1 - alpha * amplitude
            a0 = 1 + alpha / amplitude
            a1 = b1
            a2 = 1 - alpha / amplitude
        }
        b0 /= a0
        b1 /= a0
        b2 /= a0
        a1 /= a0
        a2 /= a0
    }

    @inline(__always) mutating func filter(_ input: Sample) -> Sample {
        let output = input * b0 + z1
        z1 = input * b1 - output * a1 + z2
        z2 = input * b2 - output * a2
        return output
    }
}

private nonisolated struct DSPChain {
    var filters = InlineArray<6, Biquad>(repeating: Biquad())
    var count = 0
    var gain = 1.0
    var bypass: Bool { count == 0 && gain == 1 }

    init() {}

    init(_ parameters: DSPParameters, rate: Double, integrated: Double?, peak: Double?) {
        let correction = parameters.normalizationDB(integrated: integrated, peak: peak) ?? 0
        gain = pow(10, (correction + min(12, max(-18, parameters.preampDB))) / 20)
        for i in parameters.bands.indices where parameters.bands[i].gainDB != 0 {
            filters[count] = Biquad(parameters.bands[i], rate: rate)
            count += 1
        }
        if parameters.bassDB > 0 {
            filters[count] = Biquad(EQBand(frequency: 120, gainDB: parameters.bassDB), rate: rate, lowShelf: true)
            count += 1
        }
    }

    @inline(__always) mutating func render(_ input: Sample) -> Sample {
        var sample = input * gain
        for i in 0..<count { sample = filters[i].filter(sample) }
        return sample
    }
}

/// Serial, per-item state owned by the audio tap. Hot path uses fixed storage,
/// no blocking locks, and no UI, device or preferences calls.
nonisolated final class DSPProcessor {
    private let control: DSPControl
    private let integrated: Double?
    private let peak: Double?
    private var parameters: DSPParameters
    private var initialized = false
    private var rate = 0.0
    private var floatPCM = false
    private var stereo = false
    private var stride = 1
    private var chain = DSPChain()
    private var old = DSPChain()
    private var fadeRemaining = 0
    private var fadeLength = 1
    private var release = 0.0
    private var limiterGain = 1.0

    init(control: DSPControl, integrated: Double?, peak: Double?) {
        self.control = control
        parameters = control.initial()
        self.integrated = integrated
        self.peak = peak
    }

    func configure(_ format: AudioStreamBasicDescription) {
        rate = 0
        let flags = format.mFormatFlags
        let channels = Int(format.mChannelsPerFrame)
        guard format.mFormatID == kAudioFormatLinearPCM, (1...2).contains(channels),
              flags & kAudioFormatFlagIsBigEndian == 0, (8000...768_000).contains(format.mSampleRate) else { return }
        floatPCM = flags & kAudioFormatFlagIsFloat != 0
        stereo = channels == 2
        stride = flags & kAudioFormatFlagIsNonInterleaved == 0 ? channels : 1
        guard floatPCM || flags & kAudioFormatFlagIsSignedInteger != 0,
              format.mBitsPerChannel == (floatPCM ? 32 : 16),
              format.mBytesPerFrame == stride * (floatPCM ? 4 : 2) else { return }
        rate = format.mSampleRate
        fadeLength = Int(rate * 0.015)
        release = 1 - exp(-1 / (0.080 * rate))
        reset()
    }

    func reset() {
        initialized = false
        fadeRemaining = 0
        limiterGain = 1
        chain = DSPChain()
    }

    private func refresh() {
        guard fadeRemaining == 0 else { return }
        if let latest = control.update(since: parameters.revision) {
            parameters = latest
        } else if initialized {
            return
        }
        // Crossfade two stable filters rather than interpolating poles.
        old = chain
        chain = DSPChain(parameters, rate: rate, integrated: integrated, peak: peak)
        if initialized && !(old.bypass && chain.bypass) { fadeRemaining = fadeLength }
        initialized = true
    }

    func process(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        guard rate > 0, frames > 0 else { return }
        refresh()
        guard !chain.bypass || fadeRemaining > 0 else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(list)
        let width = floatPCM ? 4 : 2
        guard buffers.count > 0, let left = buffers[0].mData,
              frames <= Int(buffers[0].mDataByteSize) / (stride * width) else { return }
        let right: UnsafeMutableRawPointer
        if stereo && stride == 1 {
            guard buffers.count > 1, let other = buffers[1].mData,
                  frames <= Int(buffers[1].mDataByteSize) / width else { return }
            right = other
        } else {
            right = stereo ? left + width : left
        }

        if floatPCM {
            let l = left.assumingMemoryBound(to: Float.self)
            let r = right.assumingMemoryBound(to: Float.self)
            for i in 0..<frames {
                let j = i * stride
                let y = render(Sample(Double(l[j]), Double(r[j])))
                l[j] = Float(y.x)
                if stereo { r[j] = Float(y.y) }
            }
        } else {
            let l = left.assumingMemoryBound(to: Int16.self)
            let r = right.assumingMemoryBound(to: Int16.self)
            for i in 0..<frames {
                let j = i * stride
                let y = render(Sample(Double(l[j]), Double(r[j])) / 32768) * 32768
                l[j] = Int16(clamping: Int(y.x.rounded()))
                if stereo { r[j] = Int16(clamping: Int(y.y.rounded())) }
            }
        }
    }

    @inline(__always) private func render(_ input: Sample) -> Sample {
        var y = chain.render(input)
        if fadeRemaining > 0 {
            let weight = Double(fadeRemaining) / Double(fadeLength)
            y += (old.render(input) - y) * weight
            fadeRemaining -= 1
        }
        // Linked sample-peak limiter (−1 dBFS) keeps the stereo image intact.
        // Leave the original samples alone once the fade back to bypass ends.
        if chain.bypass && fadeRemaining == 0 { return input }
        let magnitude = max(abs(y.x), abs(y.y))
        limiterGain += (1 - limiterGain) * release
        if magnitude * limiterGain > 0.891250938 { limiterGain = 0.891250938 / magnitude }
        return y * limiterGain
    }
}
