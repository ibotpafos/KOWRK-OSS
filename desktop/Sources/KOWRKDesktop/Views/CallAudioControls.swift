import LiveKit
import SwiftUI

struct CallAudioControls: View {
    let call: WorkspaceCall
    @AppStorage("micNoiseSuppression") private var noiseSuppression = CallAudioDefaults.noiseSuppression
    @AppStorage("micRNNoise") private var rnnoise = CallAudioDefaults.rnnoise
    @AppStorage("micEchoCancellation") private var echoCancellation = CallAudioDefaults.echoCancellation
    @AppStorage("micAutoGain") private var autoGain = CallAudioDefaults.autoGain
    @AppStorage("micHighpass") private var highpass = CallAudioDefaults.highpass
    @AppStorage("callOutputVolume") private var outputVolume = CallAudioDefaults.outputVolume

    var body: some View {
        @Bindable var devices = call.audioDevices
        VStack(alignment: .leading, spacing: 10) {
            devicePicker("Микрофон", devices: devices.inputs, selection: $devices.inputID)
            devicePicker("Динамики", devices: devices.outputs, selection: $devices.outputID)
            Divider()
            Toggle("Шумоподавление", isOn: $noiseSuppression)
                .disabled(rnnoise)
                .help("Убирает постоянный шум: вентилятор, клавиатуру, улицу")
            Toggle("Шумодав RNNoise", isOn: $rnnoise)
                .help("Готовый RNNoise из Rust-ядра. Заменяет встроенное шумоподавление, работает на 48 кГц.")
            Toggle("Эхоподавление", isOn: $echoCancellation)
                .help("Не даёт колонкам попадать в микрофон")
            Toggle("Автоусиление микрофона", isOn: $autoGain)
                .help("Подстраивает громкость речи под собеседника")
            Toggle("Срез низких частот", isOn: $highpass)
                .help("Срезает гул и вибрацию стола")
            Text("Обработка микрофона применяется при следующем звонке.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            Slider(value: $outputVolume, in: 0...2, step: 0.05) {
                Text("Громкость собеседника")
            }
            .accessibilityValue(outputVolume.formatted(.percent))
            Text(outputVolume.formatted(.percent))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .onChange(of: outputVolume) { _, _ in call.applyOutputVolume() }
    }

    private func devicePicker(_ title: String, devices: [AudioDevice], selection: Binding<String>) -> some View {
        Picker(title, selection: selection) {
            Text("Системное устройство").tag("")
            ForEach(devices) { device in
                Text(device.name).tag(device.id)
            }
            if !selection.wrappedValue.isEmpty, !devices.contains(where: { $0.id == selection.wrappedValue }) {
                Text("Недоступно · используется системное").tag(selection.wrappedValue)
            }
        }
    }
}
