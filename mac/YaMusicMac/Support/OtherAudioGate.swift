import Foundation

/// One sample represents a 100 ms meter window. Short gaps between syllables
/// don't reset the onset, and longer silence is required for resuming.
nonisolated struct OtherAudioGate {
    private(set) var interrupted = false
    private var audibleWindows = 0
    private var quietWindows = 0

    mutating func sample(_ audible: Bool?) -> Bool? {
        // No callback / failed observation is not the same as silence.
        guard let audible else {
            audibleWindows = 0
            quietWindows = 0
            return nil
        }
        if audible {
            quietWindows = 0
            guard !interrupted else { return nil }
            audibleWindows += 1
            guard audibleWindows >= 8 else { return nil }
            audibleWindows = 0
            interrupted = true
            return true
        }
        quietWindows = min(quietWindows + 1, 8)
        if interrupted, quietWindows >= 8 {
            interrupted = false
            quietWindows = 0
            return false
        }
        if !interrupted, quietWindows >= 3 { audibleWindows = 0 }
        return nil
    }
}
