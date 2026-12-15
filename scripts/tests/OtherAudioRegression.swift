import CoreAudio
import Foundation

@main
struct OtherAudioRegression {
    static func main() {
        var gate = OtherAudioGate()
        func sample(_ audible: Bool?, times: Int = 1, expects expected: Bool? = nil) {
            for i in 0..<times {
                let actual = gate.sample(audible)
                let wanted = i == times - 1 ? expected : nil
                precondition(actual == wanted, "Other audio expected \(String(describing: wanted)), got \(String(describing: actual))")
            }
        }

        // Three-window notification followed by silence never pauses.
        sample(true, times: 3)
        sample(false, times: 15)
        precondition(!gate.interrupted)

        // Speech with a short gap reaches eight audible windows.
        sample(true, times: 4)
        sample(false, times: 2)
        sample(true, times: 4, expects: true)
        sample(false, times: 5)
        sample(true, times: 10)
        precondition(gate.interrupted)

        // A missing callback does not resume music.
        sample(nil, times: 20)
        sample(false, times: 4)
        sample(nil)
        sample(false, times: 8, expects: false)

        // A browser can keep its stream open indefinitely while silent.
        sample(false, times: 50)
        sample(true, times: 8, expects: true)
        sample(false, times: 8, expects: false)

        // Exercise the real RT callback with synthetic PCM; no permission or recording.
        let meter = OtherAudioLevelMeter()
        let callback = meter.makeIOBlock()
        func feed(_ value: Float) {
            var samples = [Float](repeating: value, count: 256)
            samples.withUnsafeMutableBytes { bytes in
                var input = AudioBufferList(mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
                var output = AudioBufferList(mNumberBuffers: 0,
                    mBuffers: AudioBuffer(mNumberChannels: 0, mDataByteSize: 0, mData: nil))
                var ts = AudioTimeStamp()
                withUnsafePointer(to: &ts) { time in
                    withUnsafePointer(to: &input) { data in
                        withUnsafeMutablePointer(to: &output) { out in
                            callback(time, data, time, out, time)
                        }
                    }
                }
            }
        }
        precondition(meter.takeWindow() == nil)
        feed(0)
        precondition(meter.takeWindow() == false)
        feed(0.01)
        feed(0)
        precondition(meter.takeWindow() == true)
        precondition(meter.takeWindow() == nil)

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let otherPID: pid_t = ownPID == 1 ? 2 : 1
        precondition(!OtherAudioMonitor.shouldMonitor(pid: ownPID, bundle: nil))
        precondition(!OtherAudioMonitor.shouldMonitor(pid: otherPID, bundle: "com.apple.systemsoundserverd"))
        precondition(!OtherAudioMonitor.shouldMonitor(pid: otherPID, bundle: "com.apple.CoreSpeech"))
        precondition(!OtherAudioMonitor.shouldMonitor(pid: otherPID, bundle: nil, processName: "systemsoundserverd"))
        precondition(OtherAudioMonitor.shouldMonitor(pid: otherPID, bundle: "com.google.Chrome.helper"))
        precondition(OtherAudioMonitor.shouldMonitor(pid: otherPID, bundle: "ru.keepcoder.Telegram"))
        precondition(OtherAudioMonitor.shouldMonitor(pid: otherPID, bundle: nil))
        print("PASS other-audio signal debounce, missing samples, and process exclusions")
    }
}
