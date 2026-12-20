// Stand-ins for the device callback. No real Bluetooth hardware or microphone needed.
struct AudioDevice {
    let id: String
    var isDefault: Bool { id.isEmpty }
}

final class AudioManager {
    static let shared = AudioManager()
    var onDeviceUpdate: ((AudioManager) -> Void)?
    let defaultInputDevice = AudioDevice(id: "")
    let defaultOutputDevice = AudioDevice(id: "")
    var inputDevice = AudioDevice(id: "")
    var outputDevice = AudioDevice(id: "")
    var inputDevices = [AudioDevice(id: "headset")]
    var outputDevices = [AudioDevice(id: "speaker")]
}

final class WorkspaceCallSounds { var outputDeviceID: String? }
enum DiagnosticLog {
    static let shared = DiagnosticLog.audioDeviceChanged
    case audioDeviceChanged
    func record(_ event: DiagnosticLog) {}
}

@main
enum AudioRouteFixture {
    @MainActor static func main() async throws {
        let manager = AudioManager.shared
        let sounds = WorkspaceCallSounds()
        let devices = CallAudioDevices(sounds: sounds)
        devices.inputID = "headset"
        devices.outputID = "speaker"
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            precondition(condition())
        }
        try await waitFor { sounds.outputDeviceID == "speaker" }
        precondition(manager.inputDevice.id == "headset")
        manager.inputDevices = []
        manager.onDeviceUpdate?(manager)
        try await waitFor { devices.inputs.isEmpty }
        precondition(manager.inputDevice.id == "headset", "Device notification rewrote the live microphone")
        await devices.prepareForCall()
        precondition(manager.inputDevice.isDefault)
        manager.inputDevices = [AudioDevice(id: "headset")]
        manager.onDeviceUpdate?(manager)
        try await waitFor { !devices.inputs.isEmpty }
        precondition(devices.inputID == "", "Picker should show the active fallback")
        devices.inputID = "headset"
        try await waitFor { manager.inputDevice.id == "headset" }
        manager.outputDevices = []
        await devices.prepareForCall()
        manager.outputDevices = [AudioDevice(id: "speaker")]
        manager.onDeviceUpdate?(manager)
        try await waitFor { !devices.outputs.isEmpty }
        precondition(devices.outputID == "" && sounds.outputDeviceID == nil)
        devices.outputID = "speaker"
        try await waitFor { sounds.outputDeviceID == "speaker" }
        await devices.prepareForCall()
        precondition(manager.inputDevice.id == "headset")
        devices.inputID = ""
        try await waitFor { manager.inputDevice.isDefault }
        print("Audio device notifications refresh lists without reconfiguring live input")
    }
}
