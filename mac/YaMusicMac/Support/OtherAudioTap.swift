import CoreAudio
import Foundation
import Synchronization

/// Audio-thread work is just a Float32 RMS calculation and an atomic latch.
/// Neither the input buffer nor its samples leave the callback.
nonisolated final class OtherAudioLevelMeter: Sendable {
    private let window = Atomic<UInt8>(0) // 0 = unavailable, 1 = quiet, 2 = audible

    func takeWindow() -> Bool? {
        switch window.exchange(0, ordering: .relaxed) {
        case 1: return false
        case 2: return true
        default: return nil
        }
    }

    private func consume(_ buffers: UnsafePointer<AudioBufferList>) {
        var received = false
        var audible = false
        // Square stereo samples before summing, so a stereo signal cannot
        // disappear through phase cancellation in a mono downmix.
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffers))
        for buffer in list {
            guard let data = buffer.mData else { continue }
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride
            guard count > 0 else { continue }
            received = true
            let samples = data.assumingMemoryBound(to: Float.self)
            var energy: Float = 0
            for i in 0..<count {
                let x = samples[i]
                if x.isFinite { energy += x * x }
            }
            // Approximately -50 dBFS RMS. Ignore numerical noise/dither.
            if energy / Float(count) >= 0.00001 { audible = true }
        }
        guard received else { return }
        if audible {
            window.store(2, ordering: .relaxed)
        } else {
            // Quiet callbacks must not erase audible callbacks from the same
            // window. A single atomic handles races with takeWindow().
            _ = window.compareExchange(expected: 0, desired: 1, ordering: .relaxed)
        }
    }

    // AudioDeviceIOBlock is not annotated Sendable. Form it outside the main
    // actor so CoreAudio's real-time callback never asserts on actor isolation.
    func makeIOBlock() -> AudioDeviceIOBlock {
        { [self] _, input, _, _, _ in consume(input) }
    }
}

/// A private, input-only HAL device. It doesn't become a default device and
/// does not mute, reroute or record the tapped processes.
final class OtherAudioTap {
    let meter = OtherAudioLevelMeter()
    let excludedIDs: Set<AudioObjectID>
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var started = false

    private enum Failure: Error {
        case hal(OSStatus)
        case format
        case missingIOProc
    }

    init(excluding ids: Set<AudioObjectID>, bundleIDs: [String]) throws {
        excludedIDs = ids
        do {
            try open(bundleIDs: bundleIDs)
        } catch {
            stop()
            throw error
        }
    }

    isolated deinit { stop() }

    private func check(_ status: OSStatus) throws {
        if status != noErr { throw Failure.hal(status) }
    }

    private func open(bundleIDs: [String]) throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: Array(excludedIDs))
        description.name = "yMusic auto-pause"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        // The global tap also covers new browser/helper processes. Preserve
        // exclusions by bundle ID when system daemons or yMusic reconnect.
        description.bundleIDs = bundleIDs
        description.isProcessRestoreEnabled = true
        try check(AudioHardwareCreateProcessTap(description, &tapID))

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        try check(AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format))
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              format.mBitsPerChannel == 32 else { throw Failure.format }

        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "yMusic private audio monitor",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            // Start the IOProc explicitly, including during silent output.
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
            ]
        ]
        try check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &deviceID))
        try check(AudioDeviceCreateIOProcIDWithBlock(&ioProc, deviceID, nil, meter.makeIOBlock()))
        guard let ioProc else { throw Failure.missingIOProc }
        // macOS prompts for system audio access here if necessary.
        try check(AudioDeviceStart(deviceID, ioProc))
        started = true
    }

    func stop() {
        if let ioProc {
            if started { AudioDeviceStop(deviceID, ioProc) }
            AudioDeviceDestroyIOProcID(deviceID, ioProc)
        }
        ioProc = nil
        started = false
        if deviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(deviceID)
            deviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
    }
}
