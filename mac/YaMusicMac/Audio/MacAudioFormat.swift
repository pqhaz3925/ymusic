import AVFoundation

/// The encoded source, before AVPlayer decodes it or macOS converts it for the output.
nonisolated struct MacAudioFormat: Equatable, Sendable {
    let codec: String
    let sampleRate: Double
    let bitDepth: Int?
    let channels: Int
    let bitrateKbps: Int?

    static func read(_ track: AVAssetTrack) async -> Self? {
        guard let description = try? await track.load(.formatDescriptions).first,
              let format = description.audioStreamBasicDescription,
              format.mSampleRate.isFinite, format.mSampleRate > 0 else { return nil }
        let codec: String
        switch format.mFormatID {
        case kAudioFormatFLAC: codec = "FLAC"
        case kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2: codec = "HE-AAC"
        case kAudioFormatMPEG4AAC: codec = "AAC"
        case kAudioFormatMPEGLayer3: codec = "MP3"
        case kAudioFormatAppleLossless: codec = "ALAC"
        case kAudioFormatLinearPCM: codec = "PCM"
        default: codec = "Аудио"
        }
        var bits = format.mBitsPerChannel > 0 ? Int(format.mBitsPerChannel) : nil
        if format.mFormatID == kAudioFormatFLAC {
            var size = 0
            if let cookie = CMAudioFormatDescriptionGetMagicCookie(description, sizeOut: &size) {
                bits = flacDepth(UnsafeRawBufferPointer(start: cookie, count: size)) ?? bits
            }
        }
        let rate = (try? await track.load(.estimatedDataRate)) ?? 0
        return Self(codec: codec, sampleRate: format.mSampleRate, bitDepth: bits,
                    channels: Int(format.mChannelsPerFrame),
                    bitrateKbps: (1...1_000_000_000).contains(rate) ? Int((rate / 1000).rounded()) : nil)
    }

    /// The five bits spanning STREAMINFO bytes 12–13 encode bits per sample minus one.
    static func flacDepth(_ bytes: UnsafeRawBufferPointer) -> Int? {
        let start: Int
        if bytes.count == 34 {
            start = 0
        } else {
            let header: Int
            if bytes.dropFirst(4).starts(with: "dfLa".utf8) { header = 12 }
            else if bytes.starts(with: "fLaC".utf8) { header = 4 }
            else { header = 0 }
            guard bytes.count >= header + 38, bytes[header] & 0x7f == 0,
                  bytes[header + 1] == 0, bytes[header + 2] == 0, bytes[header + 3] == 34 else { return nil }
            start = header + 4
        }
        let depth = Int((bytes[start + 12] & 1) << 4 | (bytes[start + 13] >> 4)) + 1
        return (4...32).contains(depth) ? depth : nil
    }

    var badge: String {
        let rate = String(format: "%.1f", sampleRate / 1000).replacingOccurrences(of: ".0", with: "")
        if let bitDepth { return "\(codec) \(bitDepth)/\(rate)" }
        return codec
    }
}
