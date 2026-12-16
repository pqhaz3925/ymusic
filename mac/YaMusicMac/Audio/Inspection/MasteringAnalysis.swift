import Accelerate
import AVFoundation
import CoreGraphics

/// A snapshot of the decoded source, before player gain, EQ or routing. No playback buffers
/// are involved. Only the popover requests this, and closing it cancels the scan.
nonisolated struct MasteringAnalysis: Sendable {
    let spectrum: CGImage
    let sampleRate: Double
    let duration: Double
    let peakDBFS: Float?
    let dynamicsDB: Float?
    let possibleClips: Int
    let cutoffHz: Int?

    @concurrent
    static func analyze(_ url: URL) async throws -> Self {
        try Task.checkCancellation()
        guard url.isFileURL else { throw AnalysisError.unreadable }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let rate = format.sampleRate, channels = Int(format.channelCount), length = Int(file.length)
        guard (8_000...192_000).contains(rate), (1...8).contains(channels), length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384),
              let samples = buffer.floatChannelData else { throw AnalysisError.unreadable }

        var levels = Levels(rate: rate, channels: channels)
        let fft = try Spectrogram(length: length)
        var position = 0
        while position < length {
            try Task.checkCancellation()
            try file.read(into: buffer)
            let count = Int(buffer.frameLength)
            if count == 0 { break }
            for start in stride(from: 0, to: count, by: Spectrogram.size) {
                let n = min(count - start, Spectrogram.size)
                let column = min(fft.width - 1, Int(Double(position) / Double(length) * Double(fft.width)))
                for channel in 0..<channels {
                    let pcm = samples[channel] + start
                    levels.measure(pcm, count: n, channel: channel)
                    fft.add(pcm, count: n, column: column)
                }
                levels.advance(n)
                position += n
            }
            // Some FLAC/MP4 files report a few more frames than the decoder returns.
            if count < buffer.frameCapacity { break }
        }
        try Task.checkCancellation()
        guard position > 0, abs(length - position) < Int(rate * 0.1) else { throw AnalysisError.unreadable }
        return try Self(spectrum: fft.image(), sampleRate: rate, duration: Double(position) / rate,
                        peakDBFS: levels.peak > 0 ? 20 * log10(levels.peak) : nil,
                        dynamicsDB: levels.range, possibleClips: levels.clips,
                        cutoffHz: fft.cutoff(rate: rate))
    }
}

private nonisolated enum AnalysisError: Error { case unreadable }

private nonisolated struct Levels {
    var peak: Float = 0
    var clips = 0
    private var runs: [Int]
    private let window: Int
    private var power: Float = 0
    private var frames = 0
    private var rmsDB = [Float]()

    init(rate: Double, channels: Int) {
        runs = Array(repeating: 0, count: channels)
        window = Int(rate * 0.4)
    }

    mutating func measure(_ pcm: UnsafePointer<Float>, count: Int, channel: Int) {
        var sum: Float = 0, maximum: Float = 0
        vDSP_svesq(pcm, 1, &sum, vDSP_Length(count))
        vDSP_maxmgv(pcm, 1, &maximum, vDSP_Length(count))
        power += sum
        peak = max(peak, maximum)
        // Three consecutive same-polarity samples at a 16-bit rail or above.
        // Count a run once, even if it straddles a read boundary.
        var run = 0
        if maximum >= 0.999969 {
            run = runs[channel]
            for i in 0..<count {
                let sample = pcm[i]
                if sample >= 0.999969 { run = max(run, 0) + 1 }
                else if sample <= -0.999969 { run = min(run, 0) - 1 }
                else { run = 0 }
                if abs(run) == 3 { clips += 1 }
            }
        }
        runs[channel] = run
    }

    mutating func advance(_ count: Int) {
        frames += count
        guard frames >= window else { return }
        let mean = power / Float(frames * runs.count)
        if mean.isFinite, mean > 1e-7 { rmsDB.append(10 * log10(mean)) }
        power = 0
        frames = 0
    }

    /// Approx. 400 ms block RMS spread, excluding silence. Not EBU loudness range.
    var range: Float? {
        guard let maxDB = rmsDB.max() else { return nil }
        let active = rmsDB.filter { $0 >= maxDB - 40 }.sorted()
        guard active.count >= 10 else { return nil }
        return active[active.count * 95 / 100] - active[active.count / 10]
    }
}

/// Fixed-size peak-hold raster over time and frequency. Process each channel separately
/// so opposite-phase stereo content cannot disappear on summation.
private nonisolated final class Spectrogram {
    static let size = 2048
    let width: Int
    static let height = 128
    private let setup: FFTSetup
    private var window = [Float](repeating: 0, count: size)
    private var frame = [Float](repeating: 0, count: size)
    private var real = [Float](repeating: 0, count: size / 2)
    private var imag = [Float](repeating: 0, count: size / 2)
    private var power = [Float](repeating: 0, count: size / 2)
    private var total = [Float](repeating: 0, count: size / 2)
    private var pixels: [Float]
    private var windows = 0
    private static let scale = 4 / Float(size * size)

    init(length: Int) throws {
        width = min(640, 1 + (length - 1) / Self.size)
        pixels = [Float](repeating: 0, count: width * Self.height)
        guard let setup = vDSP_create_fftsetup(vDSP_Length(Self.size.trailingZeroBitCount), FFTRadix(kFFTRadix2))
        else { throw AnalysisError.unreadable }
        self.setup = setup
        vDSP_hann_window(&window, vDSP_Length(Self.size), Int32(vDSP_HANN_DENORM))
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    func add(_ pcm: UnsafePointer<Float>, count: Int, column: Int) {
        let n = Self.size
        vDSP_vmul(pcm, 1, window, 1, &frame, 1, vDSP_Length(count))
        if count < n { for i in count..<n { frame[i] = 0 } }
        real.withUnsafeMutableBufferPointer { r in
            imag.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                frame.withUnsafeBufferPointer {
                    $0.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, vDSP_Length(n.trailingZeroBitCount), FFTDirection(FFT_FORWARD))
                split.imagp[0] = 0 // The DC slot also holds the Nyquist component.
                vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(n / 2))
            }
        }
        windows += 1
        let bins = n / 2 / Self.height
        for row in 0..<Self.height {
            var maximum: Float = 0
            for index in (row * bins)..<((row + 1) * bins) {
                maximum = max(maximum, power[index])
                total[index] += power[index]
            }
            let pixel = row * width + column
            pixels[pixel] = max(pixels[pixel], maximum)
        }
    }

    /// Require sustained broadband energy below the edge and a quiet high-frequency
    /// tail. A filter at recording/mastering can produce the same result as a codec.
    func cutoff(rate: Double) -> Int? {
        guard rate >= 36_000, windows >= 32 else { return nil }
        let band = 250
        let db: [Float] = (0..<Int(rate / 2) / band).map { index in
            let start = Int(Double(index * band * Self.size) / rate)
            let end = Int(Double((index + 1) * band * Self.size) / rate)
            let energy = total[start..<end].reduce(0, +) * Self.scale / Float(windows * (end - start))
            return 10 * log10(max(1e-12, energy))
        }
        var best: Int?
        var strongest: Float = 30
        for i in (12_000 / band)...min(20_000 / band, db.count - 6) {
            let below = db[(i - 5)..<(i - 1)].min()!
            let above = db[(i + 1)...].max()!
            if below > -80, above < -80, below - above > strongest {
                strongest = below - above
                best = i * band
            }
        }
        return best
    }

    func image() throws -> CGImage {
        let w = width, h = Self.height
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        // Fixed colour scale from -100 to 0 dBFS. Never brighten silence.
        let colors: [SIMD3<Float>] = [SIMD3(12, 12, 24), SIMD3(56, 32, 99), SIMD3(179, 54, 97),
                                      SIMD3(248, 140, 50), SIMD3(255, 236, 151)]
        for y in 0..<h {
            for x in 0..<w {
                let db = 10 * log10(max(1e-10, pixels[y * w + x] * Self.scale))
                let t = min(4, max(0, (db + 100) / 25))
                let i = min(3, Int(t))
                let color = colors[i] + (colors[i + 1] - colors[i]) * (t - Float(i))
                let offset = ((h - 1 - y) * w + x) * 4
                for c in 0..<3 { rgba[offset + c] = UInt8(color[c]) }
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw AnalysisError.unreadable }
        return image
    }
}
