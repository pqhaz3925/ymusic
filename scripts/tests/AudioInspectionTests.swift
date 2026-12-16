import AVFoundation

@main struct AudioInspectionTests {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 20_480)!
        buffer.frameLength = buffer.frameCapacity
        let channels = buffer.floatChannelData!

        func write(_ name: String, _ sample: (Int, Int) -> Float) throws -> URL {
            let url = root.appendingPathComponent(name + ".caf")
            var settings = format.settings
            settings[AVLinearPCMIsNonInterleaved] = false
            let file = try AVAudioFile(forWriting: url, settings: settings)
            for block in 0..<12 {
                for frame in 0..<Int(buffer.frameLength) {
                    let value = sample(block, frame)
                    channels[0][frame] = value
                    channels[1][frame] = -value
                }
                try file.write(from: buffer)
            }
            return url
        }

        let quiet = try write("silent") { _, _ in 0 }
        let silence = try await MasteringAnalysis.analyze(quiet)
        precondition(silence.peakDBFS == nil && silence.dynamicsDB == nil)
        precondition(silence.possibleClips == 0 && silence.cutoffHz == nil)

        let url = try write("levels") { block, frame in
            if block == 0, (16_383...16_385).contains(frame) { return 1 } // Cross the read boundary.
            return (block < 6 ? 0.5 : 0.05) * sinf(2 * .pi * Float(frame) / 32)
        }
        let levels = try await MasteringAnalysis.analyze(url)
        precondition(levels.sampleRate == 48_000 && abs(levels.duration - 5.12) < 0.001)
        precondition(levels.possibleClips == 2 && levels.peakDBFS == 0)
        precondition(abs((levels.dynamicsDB ?? 0) - 20) < 0.1)
        precondition(levels.cutoffHz == nil)

        // A bank of tones up to 16 kHz. Anti-phase channels would cancel in a naïve mono mix.
        var signal = [Float](repeating: 0, count: 2048)
        for bin in stride(from: 400, to: 683, by: 3) {
            for i in signal.indices {
                signal[i] += sinf(2 * .pi * Float((i * bin) % 2048) / 2048) * 0.005
            }
        }
        let bandlimited = try write("filtered") { _, frame in signal[frame % signal.count] }
        let filtered = try await MasteringAnalysis.analyze(bandlimited)
        precondition(abs((filtered.cutoffHz ?? 0) - 16_000) <= 250)
        precondition(filtered.spectrum.width == 120 && filtered.spectrum.height == 128)

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await MasteringAnalysis.analyze(url)
        }
        do {
            _ = try await cancelled.value
            fatalError("analysis ignored cancellation")
        } catch is CancellationError {}
        print("PASS spectrum, anti-phase stereo, silence, dynamics, clip runs, cutoff and cancellation")
    }
}
