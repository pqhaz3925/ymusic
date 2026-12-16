import AVFoundation
import Observation

@Observable final class MacAudioRoute {
    static let shared = MacAudioRoute()
    var deviceName = "AirPods Pro"
    var deviceUID: String? = "headphones"
    var volumeScalar: Double? = 0.1
}

@main struct DSPTests {
    static let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!

    static func tone(_ frequency: Double = 1000, amplitude: Double = 0.1) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) {
            buffer.floatChannelData![0][i] = Float(amplitude * sin(2 * .pi * frequency * Double(i) / 48_000))
            buffer.floatChannelData![1][i] = -buffer.floatChannelData![0][i] / 2
        }
        return buffer
    }

    /// Check the settled gain and ensure the two channels retain their polarity and balance.
    static func gain(_ processor: DSPProcessor, hz: Double = 1000, amplitude: Double = 0.1) -> Double {
        let buffer = tone(hz, amplitude: amplitude)
        processor.process(buffer.mutableAudioBufferList, frames: Int(buffer.frameLength))
        var peak: Float = 0
        for i in 2400..<4800 {
            let l = buffer.floatChannelData![0][i], r = buffer.floatChannelData![1][i]
            precondition(l.isFinite && abs(l) <= 0.89126 && r == -l / 2)
            peak = max(peak, abs(l))
        }
        return 20 * log10(Double(peak) / amplitude)
    }

    static func renderTap(_ url: URL, dsp: MacDSP) async throws {
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        try AVAudioFile(forWriting: url, settings: settings).write(from: tone())
        let asset = AVURLAsset(url: url)
        let audio = try await asset.loadTracks(withMediaType: .audio)[0]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: [audio], audioSettings: format.settings)
        let track = Track(id: "fixture", title: "", integratedLUFS: -8, truePeakDB: 0)
        output.audioMix = SpectrumTap.audioMix(for: audio, publishingTo: SpectrumSource(),
                                               dsp: dsp.makeProcessor(track: track))
        let provider = reader.outputProvider(for: output)
        try reader.start()
        var peak: Float = 0
        while let sample = try await provider.next() {
            let maximum = try sample.withUnsafeSampleBuffer { buffer in
                try buffer.withAudioBufferList { list, _ -> Float in
                    let block = list[0]
                    let input = block.mData!.assumingMemoryBound(to: Float.self)
                    var highest: Float = 0
                    for i in 0..<(Int(block.mDataByteSize) / 4) { highest = max(highest, abs(input[i])) }
                    return highest
                }
            }
            peak = max(peak, maximum)
        }
        precondition(abs(peak - 0.0501187) < 0.0001, "unexpected normalized peak \(peak)")
        print("PASS offline AVFoundation tap with visualizer idle, −6 dB R128")
    }

    static func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition() {
            precondition(ContinuousClock.now < deadline, "output profile did not refresh")
            await Task.yield()
        }
    }

    static func interleavedPCM(_ dsp: MacDSP, track: Track) {
        let processor = dsp.makeProcessor(track: track)
        let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44_100, channels: 2, interleaved: true)!
        let buffer = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 32)!
        buffer.frameLength = 32
        let samples = buffer.int16ChannelData![0]
        for i in 0..<64 { samples[i] = i.isMultiple(of: 2) ? 4096 : -1024 }
        processor.configure(pcm.streamDescription.pointee)
        processor.process(buffer.mutableAudioBufferList, frames: 32)
        precondition(samples[62] == 2053 && samples[63] == -513)
        print("PASS interleaved signed 16-bit stereo at 44.1 kHz")
    }

    static func main() async throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let dsp = MacDSP(defaults: defaults)
        let track = Track(id: "t", title: "")
        let first = dsp.makeProcessor(track: track)
        let next = dsp.makeProcessor(track: Track(id: "n", title: "", integratedLUFS: -8, truePeakDB: 0))
        for processor in [first, next] { processor.configure(format.streamDescription.pointee) }

        let clean = tone(amplitude: 1)
        let original = tone(amplitude: 1)
        first.process(clean.mutableAudioBufferList, frames: 4800)
        for channel in 0..<2 {
            precondition(memcmp(clean.floatChannelData![channel], original.floatChannelData![channel], 4800 * 4) == 0)
        }
        dsp.normalize = true
        precondition(dsp.processingSummary(for: track) == "Нет данных R128")
        first.process(clean.mutableAudioBufferList, frames: 4800)
        precondition(memcmp(clean.floatChannelData![0], original.floatChannelData![0], 4800 * 4) == 0)
        precondition(abs(gain(first)) < 0.01 && abs(gain(next) + 6) < 0.01)
        let p = DSPProfile().parameters(volume: 1, targetLUFS: -14)
        precondition(p.normalizationDB(integrated: -26, peak: -4) == 3)
        precondition(p.normalizationDB(integrated: -26, peak: nil) == 0)
        precondition(p.normalizationDB(integrated: nil, peak: -2) == nil)
        print("PASS untouched bypass, missing metadata and true-peak guard")
        interleavedPCM(dsp, track: Track(id: "s16", title: "", integratedLUFS: -8))
        try await renderTap(URL(fileURLWithPath: CommandLine.arguments[1]), dsp: dsp)

        var eq = DSPProfile(enabled: true, preampDB: -2)
        eq.bands[2] = EQBand(frequency: 1000, gainDB: 6, q: 2)
        dsp.profile = eq
        precondition(abs(gain(first) - 4) < 0.02 && abs(gain(next) + 2) < 0.02)
        precondition(abs(gain(first, hz: 100) + 2) < 0.1)
        dsp.profile = DSPProfile(enabled: true, preampDB: 12)
        precondition(gain(first, amplitude: 0.8) < 1)
        print("PASS live EQ and preamp on current and queued tracks, stereo-linked peak limiter")

        dsp.normalize = false
        dsp.profile = DSPProfile(enabled: true, bassCompensation: true)
        first.reset()
        precondition(gain(first, hz: 40) > 3.8)
        MacAudioRoute.shared.volumeScalar = 0.9
        await waitUntil { dsp.processingSummary(for: track) == "Без обработки" }
        precondition(abs(gain(first, hz: 40)) < 0.1)
        dsp.profile = .airPods
        MacAudioRoute.shared.deviceUID = "other"
        await waitUntil { !dsp.profile.enabled }
        precondition(dsp.profile == DSPProfile())
        MacAudioRoute.shared.deviceUID = "headphones"
        await waitUntil { dsp.profile.enabled }
        precondition(dsp.profile == .airPods && MacDSP(defaults: defaults).profile == .airPods)
        print("PASS low-volume compensation and isolated, persistent output profiles")
    }
}
