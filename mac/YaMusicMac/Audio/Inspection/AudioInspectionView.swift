import SwiftUI

/// Popover for the player badge. Source metadata and the system output describe
/// different parts of the signal path; the Bluetooth codec is not inferred.
struct AudioInspectionView: View {
    @Environment(Player.self) private var player
    private let route = MacAudioRoute.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(player.current?.fullTitle ?? "Качество звука")
                .font(.title3.bold())
                .lineLimit(1)
            VStack(alignment: .leading, spacing: 9) {
                stage("Источник", icon: "waveform", value: source, compact: true)
                if let level = player.current?.integratedLUFS {
                    var reading: String {
                        let peak = player.current?.truePeakDB.map { String(format: " · %+.1f dBTP", $0) } ?? ""
                        return String(format: "%.1f LUFS", level) + peak
                    }
                    stage("Громкость", icon: "speaker.wave.2", value: reading)
                }
                stage("Обработка", icon: "slider.horizontal.3", value: MacDSP.shared.processingSummary(for: player.current))
                stage("Выход", icon: route.isBluetooth ? "headphones" : "hifispeaker", value: output)
                if route.isBluetooth {
                    Text("При передаче по Bluetooth звук может сжиматься.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            if let url = player.analysisURL {
                AnalysisPanel(url: url).id(url)
            } else {
                Label("Анализ станет доступен после загрузки трека в кэш.", systemImage: "arrow.down.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .frame(width: 415, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func stage(_ label: String, icon: String, value: String, compact: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).foregroundStyle(Theme.accent).frame(width: 16)
            Text(label).foregroundStyle(.secondary).frame(width: 74, alignment: .leading)
            Text(value).lineLimit(compact ? 1 : 2).minimumScaleFactor(0.86).help(value)
        }
        .font(.callout)
    }

    private var source: String {
        guard let format = player.audioFormat else { return "Определяем формат…" }
        var values = [format.codec]
        if let bits = format.bitDepth { values.append("\(bits) бит") }
        values.append(kilohertz(format.sampleRate))
        if format.channels > 0 {
            values.append(format.channels == 2 ? "стерео" : format.channels == 1 ? "моно" : "\(format.channels) кан.")
        }
        if let rate = format.bitrateKbps ?? player.currentBitrateKbps, rate > 0 {
            values.append("≈\(rate) кбит/с")
        }
        return values.joined(separator: " · ")
    }

    private var output: String {
        var values = [route.deviceName]
        if route.sampleRate > 0 { values.append(kilohertz(route.sampleRate)) }
        if route.isBluetooth { values.append("Bluetooth") }
        return values.joined(separator: " · ")
    }
}

private func kilohertz(_ hz: Double) -> String {
    (hz / 1000).formatted(.number.precision(.fractionLength(0...2))) + " кГц"
}

private struct AnalysisPanel: View {
    let url: URL
    @State private var result: MasteringAnalysis?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Спектрограмма").font(.headline)
                Spacer()
                Text("До обработки").font(.caption).foregroundStyle(.secondary)
            }
            if let result {
                graph(result)
                HStack(spacing: 0) {
                    metric("Пик", db(result.peakDBFS, unit: "дБFS"),
                           help: "Пиковый уровень отсчётов файла, без оценки межсемпловых пиков.")
                    metric("Динамика", db(result.dynamicsDB, unit: "дБ"),
                           help: "Разница 95-го и 10-го процентилей RMS за ≈400 мс без тишины. Для коротких треков данных может не хватить.")
                    metric("Риск клиппинга", "\(result.possibleClips)",
                           help: "Серии из трёх и более отсчётов подряд у одного предела шкалы. Считаем по каналам. Это возможный признак клиппинга.")
                }
                if let hz = result.cutoffHz {
                    Text("Резкий спад около \(kilohertz(Double(hz))). Такое бывает при сжатии с потерями или фильтрации во время записи.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if failed {
                Text("Не удалось прочитать файл для анализа.").foregroundStyle(.secondary)
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Анализируем трек…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 128)
            }
        }
        .task(priority: .utility) {
            guard result == nil else { return }
            do {
                let analysis = try await MasteringAnalysis.analyze(url)
                if !Task.isCancelled { result = analysis }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    private func graph(_ value: MasteringAnalysis) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .trailing, spacing: 0) {
                Text(kilohertz(value.sampleRate / 2))
                Spacer()
                Text(kilohertz(value.sampleRate / 4))
                Spacer()
                Text("0 Гц")
            }
            .frame(height: 124)
            VStack(spacing: 4) {
                Image(decorative: value.spectrum, scale: 2)
                    .resizable()
                    .frame(height: 124)
                    .overlay { PlaybackMarker() }
                    .clipShape(.rect(cornerRadius: 7))
                HStack {
                    Text("0:00")
                    Spacer()
                    Text(Fmt.time(value.duration))
                }
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Спектр до \(kilohertz(value.sampleRate / 2)), длительность \(Fmt.time(value.duration))")
        .help("Время слева направо, частота снизу вверх. Чем светлее цвет, тем сильнее сигнал на этой частоте.")
    }

    private func db(_ value: Float?, unit: String) -> String {
        guard let value else { return "—" }
        let rounded = (value * 10).rounded() / 10
        return (rounded == 0 ? Float.zero : rounded).formatted(.number.precision(.fractionLength(1))) + " " + unit
    }

    private func metric(_ label: String, _ reading: String, help: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(reading).font(.body.monospacedDigit().weight(.medium))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(help)
        .accessibilityElement(children: .combine)
        .accessibilityHint(help)
    }
}

/// Keep half-second playhead updates local to the cursor.
private struct PlaybackMarker: View {
    @Environment(Player.self) private var player

    var body: some View {
        GeometryReader { proxy in
            Rectangle().fill(.white.opacity(0.85)).frame(width: 1)
                .offset(x: (proxy.size.width - 1) * min(1, max(0, player.progress)))
        }
    }
}
