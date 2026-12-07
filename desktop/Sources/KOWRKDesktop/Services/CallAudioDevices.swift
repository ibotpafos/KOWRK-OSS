import Foundation
import LiveKit
import Observation

@MainActor @Observable
final class CallAudioDevices {
    private let manager = AudioManager.shared
    private let routeRefresh = CallHandoff()
    private weak var sounds: WorkspaceCallSounds?
    private(set) var inputs: [AudioDevice] = []
    private(set) var outputs: [AudioDevice] = []

    var inputID = UserDefaults.standard.string(forKey: "callInputDevice") ?? "" {
        didSet {
            guard inputID != oldValue else { return }
            UserDefaults.standard.set(inputID, forKey: "callInputDevice")
            apply()
        }
    }
    var outputID = UserDefaults.standard.string(forKey: "callOutputDevice") ?? "" {
        didSet {
            guard outputID != oldValue else { return }
            UserDefaults.standard.set(outputID, forKey: "callOutputDevice")
            apply()
        }
    }

    init(sounds: WorkspaceCallSounds) {
        self.sounds = sounds
        manager.onDeviceUpdate = { [weak self] _ in
            DiagnosticLog.shared.record(.audioDeviceChanged)
            Task { @MainActor in
                // Core Audio can publish intermediate Bluetooth input/output lists.
                self?.routeRefresh.schedule(after: CallHandoff.audioRouteDelay) { [weak self] in
                    self?.refresh()
                }
            }
        }
        refresh()
    }

    private func refresh() {
        inputs = manager.inputDevices.filter { !$0.isDefault }
        outputs = manager.outputDevices.filter { !$0.isDefault }
        apply()
    }

    private func apply() {
        let input = inputs.first { $0.id == inputID } ?? manager.defaultInputDevice
        let output = outputs.first { $0.id == outputID } ?? manager.defaultOutputDevice
        if manager.inputDevice.id != input.id { manager.inputDevice = input }
        if manager.outputDevice.id != output.id { manager.outputDevice = output }
        sounds?.outputDeviceID = output.isDefault ? nil : output.id
    }
}
