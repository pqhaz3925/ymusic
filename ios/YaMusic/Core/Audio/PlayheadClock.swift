import Foundation
import Synchronization

#if canImport(AVFAudio) && os(iOS)
import AVFAudio
#elseif os(macOS)
import CoreAudio
#endif

/// Where the playhead is, readable from the audio thread without a lock.
///
/// An audio tap sees samples well before they are heard (about half a second with `AVPlayer`),
/// so the analyser must hold its results until the playhead reaches them. The player sets the
/// mapping on state changes (play, pause, seek, stall); in between the playhead just follows
/// the host clock.
nonisolated final class PlayheadClock: Sendable {
    private static let stopped = Int64.min
    /// Media time minus host uptime, in nanoseconds; `stopped` while nothing is sounding.
    private let offset = Atomic<Int64>(stopped)
    /// Extra visual timing offset (seconds) for the current audio output route:
    /// negative delays visuals slightly to match Bluetooth/AirPods acoustic latency beyond what
    /// CoreAudio reports into AVPlayer's timebase.
    private let routeTrimNs = Atomic<Int64>(0)
    private let lastRouteCheckNs = Atomic<Int64>(0)

    /// Playback is running at normal speed and is at `mediaTime` right now.
    func run(from mediaTime: TimeInterval) {
        guard mediaTime.isFinite, abs(mediaTime) < 1e7 else { stop(); return }
        offset.store(Int64(mediaTime * 1e9) - Self.uptime(), ordering: .relaxed)
        refreshRouteIfNeeded()
    }

    /// Playback is paused, stalled, seeking or over.
    func stop() { offset.store(Self.stopped, ordering: .relaxed) }

    /// Media time being heard right now, in seconds; `nil` while stopped.
    var now: Double? {
        let o = offset.load(ordering: .relaxed)
        guard o != Self.stopped else { return nil }
        let trim = routeTrimNs.load(ordering: .relaxed)
        return Double(o + Self.uptime() + trim) / 1e9
    }

    /// Check at most once every 2 seconds whether output is on Bluetooth (AirPods etc.).
    /// `AVPlayer`'s timebase already compensates the CoreAudio-reported device latency
    /// (e.g. ~160 ms on AirPods Pro), but real Bluetooth acoustic output typically trails that
    /// report by another ~20–25 ms due to headset DSP/ANC buffering.
    private func refreshRouteIfNeeded() {
        let t = Self.uptime()
        let prev = lastRouteCheckNs.load(ordering: .relaxed)
        guard t - prev > 2_000_000_000 else { return }
        lastRouteCheckNs.store(t, ordering: .relaxed)
        let trim: Double = Self.isBluetoothOutput() ? -0.022 : 0.0
        routeTrimNs.store(Int64(trim * 1e9), ordering: .relaxed)
    }

    private static func isBluetoothOutput() -> Bool {
        #if canImport(AVFAudio) && os(iOS)
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return outputs.contains { port in
            port.portType == .bluetoothA2DP || port.portType == .bluetoothHFP || port.portType == .bluetoothLE
        }
        #elseif os(macOS)
        var devID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr,
              devID != 0 else { return false }
        var transport: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        addr.mSelector = kAudioDevicePropertyTransportType
        guard AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        #else
        return false
        #endif
    }

    private static func uptime() -> Int64 { Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
}
