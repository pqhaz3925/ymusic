import Foundation
import Observation

/// An editable curve stored separately for each output device.
struct DSPProfile: Codable, Equatable {
    var enabled = false
    var bassCompensation = false
    var preampDB: Double = 0
    var bands = [65.0, 250, 1_000, 3_000, 10_000].map { EQBand(frequency: $0) }

    static let airPods = DSPProfile(enabled: true, bassCompensation: true, preampDB: -2, bands: [
        EQBand(frequency: 65, gainDB: 1.5, q: 0.8), EQBand(frequency: 220, gainDB: -1),
        EQBand(frequency: 1_000), EQBand(frequency: 3_200, gainDB: -1.5, q: 1.3),
        EQBand(frequency: 9_000, gainDB: 1, q: 0.8)
    ])

    static let vocal = DSPProfile(enabled: true, preampDB: -2, bands: [
        EQBand(frequency: 90, gainDB: -2), EQBand(frequency: 300, gainDB: -1),
        EQBand(frequency: 1_300, gainDB: 1.5), EQBand(frequency: 2_500, gainDB: 2),
        EQBand(frequency: 8_000, gainDB: 1)
    ])

    func parameters(volume: Double, targetLUFS: Double?) -> DSPParameters {
        var result = DSPParameters()
        result.targetLUFS = targetLUFS
        guard enabled else { return result }
        for i in result.bands.indices where i < bands.count { result.bands[i] = bands[i] }
        result.preampDB = preampDB
        if bassCompensation {
            // A gentle +4 dB shelf at 10% volume, falling to unity at 70%.
            result.bassDB = 4 * max(0, min(1, (0.7 - volume) / 0.6))
        }
        return result
    }
}

@Observable
final class MacDSP {
    static let shared = MacDSP()
    private static let key = "ym.audioDSP.v1"

    private struct Preferences: Codable {
        var normalize = false
        var target = -14.0
        var profiles = [String: DSPProfile]()
    }

    private let control = DSPControl()
    private let defaults: UserDefaults
    private var preferences: Preferences {
        didSet {
            publish()
            if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: Self.key) }
        }
    }

    var normalize: Bool {
        get { preferences.normalize }
        set { preferences.normalize = newValue }
    }
    var targetLUFS: Double {
        get { preferences.target }
        set { preferences.target = newValue }
    }
    var profile: DSPProfile {
        get { preferences.profiles[routeKey] ?? DSPProfile() }
        set { preferences.profiles[routeKey] = newValue }
    }
    var playerVolume: Double = 1 {
        didSet { if profile.bassCompensation { publish() } }
    }
    private var routeKey = ""
    private var outputVolume: Double?
    private(set) var deviceName = ""

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        preferences = defaults.data(forKey: Self.key).flatMap {
            try? JSONDecoder().decode(Preferences.self, from: $0)
        } ?? Preferences()
        followOutput()
    }

    /// Keep processing in sync even when the settings sheet is closed.
    private func followOutput() {
        let (uid, name, volume) = withObservationTracking {
            let route = MacAudioRoute.shared
            return (route.deviceUID, route.deviceName, route.volumeScalar)
        } onChange: { [weak self] in
            Task { @MainActor in self?.followOutput() }
        }
        let changed = routeKey != (uid ?? name)
        routeKey = uid ?? name
        deviceName = name
        let volumeChanged = outputVolume != volume
        outputVolume = volume
        if changed || (volumeChanged && profile.bassCompensation) { publish() }
    }

    private var parameters: DSPParameters {
        profile.parameters(volume: (outputVolume ?? 1) * playerVolume,
                           targetLUFS: normalize ? targetLUFS : nil)
    }

    private func publish() { control.publish(parameters) }

    func makeProcessor(track: Track) -> DSPProcessor {
        DSPProcessor(control: control, integrated: track.integratedLUFS, peak: track.truePeakDB)
    }

    func processingSummary(for track: Track?) -> String {
        let p = parameters
        var names: [String] = []
        if let db = p.normalizationDB(integrated: track?.integratedLUFS, peak: track?.truePeakDB) {
            names.append(String(format: "R128 %+.1f дБ", db))
        } else if normalize {
            names.append("Нет данных R128")
        }
        if p.preampDB != 0 || p.bands.indices.contains(where: { p.bands[$0].gainDB != 0 }) {
            names.append("Эквалайзер")
        }
        if p.bassDB > 0 { names.append("Компенсация баса") }
        return names.isEmpty ? "Без обработки" : names.joined(separator: " · ")
    }
}
