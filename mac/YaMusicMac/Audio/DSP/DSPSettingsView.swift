import SwiftUI

struct DSPSettingsView: View {
    @State private var editing = false

    var body: some View {
        let dsp = MacDSP.shared
        Section("Обработка звука") {
            LabeledContent {
                Button("Настроить…") { editing = true }
            } label: {
                Text("Эквалайзер и громкость")
                Text(dsp.deviceName).lineLimit(1)
            }
        }
        .sheet(isPresented: $editing) { DSPEditor() }
    }
}

private struct DSPEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable private var dsp = MacDSP.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Обработка звука").font(.title2.bold())
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding()
            Divider()
            Form {
                Section {
                    Toggle("Выровнять громкость треков", isOn: $dsp.normalize)
                    if dsp.normalize {
                        LabeledContent("Целевой уровень") {
                            Slider(value: $dsp.targetLUFS, in: -20 ... -10, step: 1)
                                .accessibilityLabel("Целевой уровень")
                            Text("\(Int(dsp.targetLUFS)) LUFS").monospacedDigit()
                        }
                    }
                } header: {
                    Text("Все устройства")
                } footer: {
                    Text("Одна поправка на весь трек. Без данных R128 громкость остаётся исходной.")
                }

                Section {
                    Toggle("Параметрический эквалайзер", isOn: $dsp.profile.enabled)
                    HStack {
                        Text("Профиль")
                        Spacer()
                        Button("Ровный") { dsp.profile = DSPProfile(enabled: true) }
                        Button("AirPods") { dsp.profile = .airPods }
                        Button("Вокал") { dsp.profile = .vocal }
                    }
                    .buttonStyle(.bordered)
                    .help("Заменяет настройки эквалайзера для этого устройства и включает обработку.")
                    Group {
                        LabeledContent("Предусиление") {
                            Slider(value: $dsp.profile.preampDB, in: -18 ... 12, step: 0.5)
                                .accessibilityLabel("Предусиление")
                            Text(String(format: "%+.1f дБ", dsp.profile.preampDB))
                                .monospacedDigit().frame(width: 65, alignment: .trailing)
                        }
                        bands
                        Toggle(isOn: $dsp.profile.bassCompensation) {
                            Text("Компенсация баса при тихом прослушивании")
                            Text("До +4 дБ на низких частотах. Чем выше громкость, тем слабее эффект.")
                        }
                    }
                    .disabled(!dsp.profile.enabled)
                } header: {
                    Text("Устройство · \(dsp.deviceName)").lineLimit(1)
                } footer: {
                    Text("Профиль сохраняется для этого выхода. При обработке пики ограничены до −1 dBFS.")
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 680, height: 650)
    }

    private var bands: some View {
        Grid(horizontalSpacing: 18, verticalSpacing: 8) {
            GridRow {
                Text("Частота, Гц")
                Text("Добротность, Q").help("Чем выше добротность, тем уже полоса частот.")
                Text("Усиление, дБ")
            }
            .font(.callout.weight(.medium))
            ForEach(dsp.profile.bands.indices, id: \.self) { i in
                let band = $dsp.profile.bands[i]
                GridRow {
                    knob("Частота", index: i, value: band.frequency, range: 20...20_000, logarithmic: true)
                    knob("Добротность", index: i, value: band.q, range: 0.2...10)
                    knob("Усиление", index: i, value: band.gainDB, range: -12...12)
                }
            }
        }
    }

    private func knob(_ label: String, index: Int, value: Binding<Double>, range: ClosedRange<Double>,
                      logarithmic: Bool = false) -> some View {
        let digits = logarithmic ? 0 : 1
        let numeric = Binding<Double>(get: { value.wrappedValue }, set: { number in
            guard number.isFinite else { return }
            let clamped = min(range.upperBound, max(range.lowerBound, number))
            value.wrappedValue = logarithmic ? clamped.rounded() : (clamped * 10).rounded() / 10
        })
        let slider = logarithmic ? Binding<Double>(
            get: { log2(numeric.wrappedValue) }, set: { numeric.wrappedValue = exp2($0) }
        ) : numeric
        let sliderRange = logarithmic ? log2(range.lowerBound)...log2(range.upperBound) : range
        let name = "\(label), полоса \(index + 1)"
        return HStack(spacing: 6) {
            Slider(value: slider, in: sliderRange)
                .controlSize(.small)
                .accessibilityLabel(name)
                .accessibilityValue(numeric.wrappedValue.formatted(.number.precision(.fractionLength(digits))))
            TextField(name, value: numeric, format: .number.grouping(.never).precision(.fractionLength(digits)))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.callout.monospacedDigit())
                .multilineTextAlignment(.trailing)
                .frame(width: 52)
        }
    }
}
