import AppKit
import AudioToolbox
import CoreAudio
import Observation

/// Follow the system output without changing the route, volume or user-selected Spatial Audio mode.
@Observable
final class MacAudioRoute {
    static let shared = MacAudioRoute()
    private static let key = "ym.matchWiredSampleRate"
    private(set) var deviceName = "Системный выход"
    private(set) var deviceUID: String?
    private(set) var sampleRate: Double = 0
    private(set) var volumeScalar: Double?
    private(set) var isBluetooth = false
    private(set) var canMatch = false
    private(set) var problem: String?
    var matchRate = UserDefaults.standard.bool(forKey: key) {
        didSet {
            UserDefaults.standard.set(matchRate, forKey: Self.key)
            if !matchRate { restore() }
        }
    }

    private let rateAddress = PropertyAddress(kAudioDevicePropertyNominalSampleRate)
    private let volumeAddress = PropertyAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                                scope: kAudioObjectPropertyScopeOutput)
    @ObservationIgnored private var device: AudioHardwareDevice?
    @ObservationIgnored private var listener: AudioObjectPropertyListenerBlock?
    @ObservationIgnored private var original: (device: AudioHardwareDevice, rate: Double, applied: Double)?

    private init() {
        let changed: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.refresh() }
        }
        listener = changed
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyServiceRestarted] {
            var address = PropertyAddress(selector)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, changed)
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restore() }
        }
        refresh()
    }

    private func listen(_ output: AudioHardwareDevice?, add: Bool) {
        guard let output, let listener else { return }
        for var address in [rateAddress, volumeAddress, PropertyAddress(kAudioObjectPropertyName),
                            PropertyAddress(kAudioDevicePropertyDataSource, scope: kAudioObjectPropertyScopeOutput)] {
            if add {
                AudioObjectAddPropertyListenerBlock(output.id, &address, .main, listener)
            } else {
                AudioObjectRemovePropertyListenerBlock(output.id, &address, .main, listener)
            }
        }
    }

    private func refresh() {
        let output = try? AudioHardwareSystem.shared.defaultOutputDevice
        if output?.id != device?.id {
            restore()
            listen(device, add: false)
            device = output
            listen(output, add: true)
        }
        deviceName = (try? output?.name) ?? "Системный выход"
        deviceUID = try? output?.uid
        sampleRate = (try? output?.nominalSampleRate) ?? 0
        let transport = try? output?.transportType
        isBluetooth = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        let jack = PropertyAddress(kAudioDevicePropertyJackIsConnected, scope: kAudioObjectPropertyScopeOutput)
        let headphones = deviceUID?.localizedCaseInsensitiveContains("headphone") == true ||
            scalar(output, jack, UInt32.self) == 1
        canMatch = Self.isWired(transport, headphones: headphones) &&
            (try? output?.isPropertySettable(address: rateAddress)) == true
        let volume = scalar(output, volumeAddress, Float.self)
        volumeScalar = volume.flatMap { (0...1).contains($0) ? Double($0) : nil }
    }

    private func scalar<T>(_ output: AudioHardwareDevice?, _ address: AudioObjectPropertyAddress, _: T.Type) -> T? {
        guard let output, output.hasProperty(address: address),
              let data = try? output.propertyData(address: address), data.count == MemoryLayout<T>.size else { return nil }
        return data.withUnsafeBytes { $0.loadUnaligned(as: T.self) }
    }

    static func isWired(_ transport: UInt32?, headphones: Bool) -> Bool {
        switch transport {
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt,
             kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeFireWire: true
        case kAudioDeviceTransportTypeBuiltIn: headphones
        default: false
        }
    }

    func needsSwitch(to rate: Double) -> Bool {
        guard matchRate, canMatch, rate > 0, rate != sampleRate,
              let ranges = try? device?.availableNominalSampleRates else { return false }
        return ranges.contains { $0.mMinimum <= rate && rate <= $0.mMaximum }
    }

    /// Set only supported rates, before attaching an item. HAL completes the change asynchronously.
    func match(_ rate: Double) async {
        guard matchRate else { return }
        refresh()
        problem = nil
        guard let device, canMatch, sampleRate > 0, rate != sampleRate else { return }
        guard needsSwitch(to: rate) else {
            problem = "Устройство не поддерживает частоту трека. Используется системная частота."
            return
        }
        let previous = original?.applied == sampleRate ? (original?.rate ?? sampleRate) : sampleRate
        do {
            try device.setNominalSampleRate(rate)
            original = (device, previous, rate)
            for _ in 0..<20 {
                guard !Task.isCancelled, matchRate, self.device?.id == device.id else { return }
                if (try? device.nominalSampleRate) == rate { sampleRate = rate; return }
                try await Task.sleep(for: .milliseconds(20))
            }
        } catch is CancellationError { return }
        catch {}
        problem = "Не удалось переключить частоту. Воспроизведение продолжится на системной частоте."
    }

    /// Do not undo a change made by another app or the user.
    func restore() {
        problem = nil
        guard let original else { return }
        self.original = nil
        if original.rate != original.applied, (try? original.device.nominalSampleRate) == original.applied {
            try? original.device.setNominalSampleRate(original.rate)
        }
    }
}
