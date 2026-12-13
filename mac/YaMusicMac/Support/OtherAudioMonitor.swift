import CoreAudio
import Foundation
import Observation

/// Observe output *state* only. No audio tap, samples, microphone or screen recording.
@Observable
final class OtherAudioMonitor {
    private static let key = "ym.pauseForOtherAudio"
    private let defaults: UserDefaults
    private let onChange: (Bool) -> Void
    var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            defaults.set(enabled, forKey: Self.key)
            if enabled {
                start()
            } else {
                stop()
                if interrupted { interrupted = false; onChange(false) }
            }
        }
    }

    @ObservationIgnored private var processes: [AudioObjectID: AudioHardwareProcess] = [:]
    @ObservationIgnored private var settle: Task<Void, Never>?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var interrupted = false

    private let system = AudioObjectID(kAudioObjectSystemObject)
    @ObservationIgnored private lazy var listChanged: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        MainActor.assumeIsolated { self?.refreshProcesses() }
    }
    @ObservationIgnored private lazy var restarted: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        MainActor.assumeIsolated {
            guard let self, self.enabled else { return }
            // Object IDs may be reused after coreaudiod restarts.
            self.removeProcessListeners()
            self.refreshProcesses()
        }
    }
    @ObservationIgnored private lazy var outputChanged: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        MainActor.assumeIsolated { self?.refreshOutput() }
    }

    init(defaults: UserDefaults = .standard, onChange: @escaping (Bool) -> Void) {
        self.defaults = defaults
        self.onChange = onChange
        enabled = defaults.object(forKey: Self.key) as? Bool ?? true
        if enabled { start() }
    }

    isolated deinit {
        if enabled { stop() }
    }

    private func start() {
        listen(system, kAudioHardwarePropertyProcessObjectList, listChanged, add: true)
        listen(system, kAudioHardwarePropertyServiceRestarted, restarted, add: true)
        refreshProcesses()
    }

    private func stop() {
        listen(system, kAudioHardwarePropertyProcessObjectList, listChanged, add: false)
        listen(system, kAudioHardwarePropertyServiceRestarted, restarted, add: false)
        removeProcessListeners()
        settle?.cancel()
        pending?.cancel()
        running = false
    }

    private func removeProcessListeners() {
        for id in processes.keys { listen(id, kAudioProcessPropertyIsRunningOutput, outputChanged, add: false) }
        processes.removeAll()
    }

    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                        _ block: @escaping AudioObjectPropertyListenerBlock, add: Bool) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        if add {
            AudioObjectAddPropertyListenerBlock(object, &address, .main, block)
        } else {
            AudioObjectRemovePropertyListenerBlock(object, &address, .main, block)
        }
    }

    static func shouldMonitor(pid: pid_t, bundle: String?) -> Bool {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return false }
        switch bundle?.lowercased() {
        case "com.apple.notificationcenterui", "com.apple.usernotificationsd",
             "com.apple.systemuiserver", "com.apple.controlcenter", "com.apple.audio.coreaudiod",
             "com.apple.audio.systemsoundserver": return false
        default: return true
        }
    }

    private func refreshProcesses() {
        guard enabled, let all = try? AudioHardwareSystem.shared.processes else { return }
        var next: [AudioObjectID: AudioHardwareProcess] = [:]
        for process in all {
            guard let pid = try? process.pid,
                  Self.shouldMonitor(pid: pid, bundle: try? process.bundleID) else { continue }
            next[process.id] = process
            if processes[process.id] == nil {
                listen(process.id, kAudioProcessPropertyIsRunningOutput, outputChanged, add: true)
            }
        }
        for id in processes.keys where next[id] == nil {
            listen(id, kAudioProcessPropertyIsRunningOutput, outputChanged, add: false)
        }
        processes = next
        refreshOutput()
    }

    private func refreshOutput() {
        guard enabled else { return }
        // The HAL can notify us before isRunningOutput has actually changed.
        settle?.cancel()
        settle = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, let self else { return }
            update(running: hasOutput)
        }
    }

    private var hasOutput: Bool {
        processes.values.contains { (try? $0.isRunningOutput) == true }
    }

    private func update(running active: Bool) {
        guard active != running else { return }
        running = active
        pending?.cancel()
        guard interrupted != active else { return }
        // Ignore short in-app chimes, and bridge the gap between consecutive voice messages.
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(active ? 850 : 600))
            guard !Task.isCancelled, let self else { return }
            guard hasOutput == active else { update(running: !active); return }
            interrupted = active
            onChange(active)
        }
    }
}
