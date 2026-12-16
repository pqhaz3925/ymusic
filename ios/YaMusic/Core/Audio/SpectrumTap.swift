import AVFoundation
import MediaToolbox

/// A single in-place tap for file and progressive-download assets (not HLS).
/// The visualizer sees the samples after any optional Mac audio processing.
nonisolated enum SpectrumTap {
    private final class Context {
        let analyzer: SpectrumAnalyzer
        #if os(macOS)
        var dsp: DSPProcessor?
        #endif

        init(_ source: SpectrumSource) { analyzer = SpectrumAnalyzer(source: source) }
    }

    static func audioMix(for track: AVAssetTrack, publishingTo source: SpectrumSource) -> AVAudioMix? {
        audioMix(for: track, context: Context(source))
    }

    #if os(macOS)
    static func audioMix(for track: AVAssetTrack, publishingTo source: SpectrumSource, dsp: DSPProcessor?) -> AVAudioMix? {
        let context = Context(source)
        context.dsp = dsp
        return audioMix(for: track, context: context)
    }
    #endif

    /// A failed tap must not block playback. The init callback takes one reference
    /// inside Create and finalize drops it, even if the player quickly swaps items.
    private static func audioMix(for track: AVAssetTrack, context: Context) -> AVAudioMix? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(context).toOpaque(),
            init: { _, clientInfo, storageOut in
                if let clientInfo { _ = Unmanaged<Context>.fromOpaque(clientInfo).retain() }
                storageOut.pointee = clientInfo
            },
            finalize: { tap in
                Unmanaged<Context>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, format in
                let state = SpectrumTap.context(of: tap)
                state.analyzer.configure(format.pointee)
                #if os(macOS)
                state.dsp?.configure(format.pointee)
                #endif
            },
            unprepare: { tap in
                SpectrumTap.context(of: tap).analyzer.reset()
            },
            process: { tap, frames, _, buffers, framesOut, flagsOut in
                var range = CMTimeRange.invalid
                let status = MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, &range, framesOut)
                guard status == noErr else { framesOut.pointee = 0; return }
                let state = SpectrumTap.context(of: tap)
                #if os(macOS)
                if flagsOut.pointee & kMTAudioProcessingTapFlag_StartOfStream != 0 { state.dsp?.reset() }
                state.dsp?.process(buffers, frames: framesOut.pointee)
                #endif
                state.analyzer.process(buffers, frames: framesOut.pointee,
                                       mediaStart: range.start.seconds, mediaDuration: range.duration.seconds)
            })

        var tap: MTAudioProcessingTap?
        let status = withExtendedLifetime(context) {
            MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                       kMTAudioProcessingTapCreationFlag_PreEffects, &tap)
        }
        guard status == noErr, let tap else { return nil }

        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return mix
    }

    private static func context(of tap: MTAudioProcessingTap) -> Context {
        Unmanaged<Context>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    }
}
