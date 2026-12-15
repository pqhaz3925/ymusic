import CoreAudio
import Darwin
import Foundation
import Observation
import os

/// Use the actual signal level, not HAL's isRunningOutput (which can stay
/// true while a browser is silent and can fail to send an event on macOS 26).
@Observable
final class OtherAudioMonitor {
    // Opt in again on upgrade: the legacy setting didn't require audio access.
    private static let key = "ym.pauseForOtherAudioWithLevel"
    private static let systemBundles = [
        "com.apple.notificationcenterui", "com.apple.usernotificationsd",
        "com.apple.systemuiserver", "com.apple.controlcenter", "com.apple.audio.coreaudiod",
        "com.apple.audio.systemsoundserver", "com.apple.systemsoundserver",
        "com.apple.audio.systemsoundserverd", "com.apple.systemsoundserverd",
        "com.apple.CoreSpeech"
    ]
    private let defaults: UserDefaults
    private let needsMonitoring: () -> Bool
    private let onChange: (Bool) -> Void
    private let log = Logger(subsystem: "az.pqh.yamusic.mac", category: "OtherAudio")

    var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            defaults.set(enabled, forKey: Self.key)
            if enabled { start() } else { stop(); problem = nil }
        }
    }
    private(set) var problem: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var tap: OtherAudioTap?
    @ObservationIgnored private var gate = OtherAudioGate()
    @ObservationIgnored private var missedWindows = 0
    @ObservationIgnored private var ticks = 0
    @ObservationIgnored private var receivedInput = false

    init(defaults: UserDefaults = .standard, needsMonitoring: @escaping () -> Bool,
         onChange: @escaping (Bool) -> Void) {
        self.defaults = defaults
        self.needsMonitoring = needsMonitoring
        self.onChange = onChange
        enabled = defaults.bool(forKey: Self.key)
        if enabled { start() }
    }

    isolated deinit {
        task?.cancel()
        tap?.stop()
    }

    private func start() {
        problem = nil
        task = Task { [weak self] in
            while !Task.isCancelled {
                let active = self?.tick() ?? false
                try? await Task.sleep(for: active ? .milliseconds(100) : .milliseconds(500))
            }
        }
    }

    private func stop() {
        task?.cancel()
        task = nil
        releaseTap()
    }

    private func releaseTap() {
        tap?.stop()
        tap = nil
        missedWindows = 0
        ticks = 0
        receivedInput = false
        let interrupted = gate.interrupted
        gate = OtherAudioGate()
        if interrupted { onChange(false) }
    }

    private func fail(_ reason: String) {
        log.error("System audio monitor unavailable: \(reason, privacy: .public)")
        // Neither a missing permission nor a dead HAL stream is an audio
        // event. Release only our own pause, and stop until the user retries.
        releaseTap()
        task?.cancel()
        task = nil
        problem = "Не удалось получить системный звук. Проверьте разрешение macOS на запись системного аудио, затем выключите и снова включите автопаузу."
    }

    /// Keep a private tap only while music plays or is paused by us.
    private func tick() -> Bool {
        guard enabled, problem == nil else { return false }
        guard needsMonitoring() else {
            if tap != nil || gate.interrupted { releaseTap() }
            return false
        }
        if tap == nil {
            // Wait until AVPlayer has a HAL object. Never open a global tap
            // without an explicit exclusion for our own process.
            guard let ids = Self.exclusions() else { return true }
            openTap(excluding: ids)
            return true
        }

        ticks += 1
        if ticks >= 10 {
            ticks = 0
            // A new system-sound daemon or a reconnected yMusic process may
            // acquire another HAL object ID. Global tap includes new sources
            // automatically; only exclusions need to be refreshed.
            if let ids = Self.exclusions(), ids != tap?.excludedIDs {
                tap?.stop()
                tap = nil
                missedWindows = 0
                openTap(excluding: ids)
                return true
            }
        }

        let audible = tap?.meter.takeWindow()
        if audible == nil {
            missedWindows += 1
            if missedWindows >= 20 {
                // Recover a previously working tap once after a route/HAL restart.
                // Never loop on a tap that has not returned data (e.g. denied access).
                if receivedInput, let ids = Self.exclusions() {
                    tap?.stop()
                    tap = nil
                    receivedInput = false
                    missedWindows = 0
                    _ = gate.sample(nil)
                    openTap(excluding: ids)
                    return true
                }
                fail("No input callbacks")
                return false
            }
        } else {
            receivedInput = true
            missedWindows = 0
        }
        if let change = gate.sample(audible) { onChange(change) }
        return true
    }

    private func openTap(excluding ids: Set<AudioObjectID>) {
        let bundles = Self.systemBundles + [Bundle.main.bundleIdentifier ?? "az.pqh.yamusic.mac"]
        do {
            tap = try OtherAudioTap(excluding: ids, bundleIDs: bundles)
        } catch {
            fail(String(describing: error))
        }
    }

    static func shouldMonitor(pid: pid_t, bundle: String?, processName: String? = nil) -> Bool {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return false }
        if let bundle {
            let lower = bundle.lowercased()
            if lower == Bundle.main.bundleIdentifier?.lowercased()
                || systemBundles.contains(where: { $0.lowercased() == lower }) { return false }
        }
        switch processName?.lowercased() {
        case "systemsoundserverd", "systemsoundserver", "corespeechd", "coreaudiod": return false
        default: return true
        }
    }

    private static func processName(pid: pid_t) -> String? {
        var bytes = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        let count = bytes.withUnsafeMutableBytes { buffer in
            proc_name(pid, buffer.baseAddress, UInt32(buffer.count))
        }
        guard count > 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func exclusions() -> Set<AudioObjectID>? {
        guard let all = try? AudioHardwareSystem.shared.processes else { return nil }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var foundSelf = false
        var excluded: Set<AudioObjectID> = []
        for process in all {
            guard let pid = try? process.pid else { continue }
            if pid == ownPID { foundSelf = true }
            let bundle = try? process.bundleID
            let name = bundle == nil || bundle == "" ? processName(pid: pid) : nil
            if !shouldMonitor(pid: pid, bundle: bundle, processName: name) { excluded.insert(process.id) }
        }
        return foundSelf ? excluded : nil
    }
}
