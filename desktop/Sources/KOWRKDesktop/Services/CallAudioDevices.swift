import Foundation
import LiveKit
import Observation
import OSLog

@MainActor @Observable
final class CallAudioDevices {
    nonisolated private static let logger = Logger(subsystem: "ru.generaldigits.kowrk", category: "Call")
    private let manager = AudioManager.shared
    private let routeRefresh = CallHandoff()
    private let routeQueue = DispatchQueue(label: "kowrk.call.audio-route", qos: .userInitiated)
    private var refreshing = false
    private var needsRefresh = false
    private weak var sounds: WorkspaceCallSounds?
    private(set) var inputs: [AudioDevice] = []
    private(set) var outputs: [AudioDevice] = []

    var inputID = UserDefaults.standard.string(forKey: "callInputDevice") ?? "" {
        didSet {
            guard inputID != oldValue else { return }
            UserDefaults.standard.set(inputID, forKey: "callInputDevice")
            refresh()
        }
    }
    var outputID = UserDefaults.standard.string(forKey: "callOutputDevice") ?? "" {
        didSet {
            guard outputID != oldValue else { return }
            UserDefaults.standard.set(outputID, forKey: "callOutputDevice")
            refresh()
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
        needsRefresh = true
        guard !refreshing else { return }
        refreshing = true
        Task { await refreshRoutes() }
    }

    private func refreshRoutes() async {
        while needsRefresh {
            needsRefresh = false
            let inputID = inputID
            let outputID = outputID
            let (inputs, outputs, selectedOutput) = await withCheckedContinuation { continuation in
                routeQueue.async {
                    continuation.resume(returning: Self.readRoute(inputID: inputID, outputID: outputID))
                }
            }
            self.inputs = inputs
            self.outputs = outputs
            if outputID == self.outputID { sounds?.outputDeviceID = selectedOutput }
        }
        refreshing = false
    }

    nonisolated private static func readRoute(inputID: String, outputID: String) -> ([AudioDevice], [AudioDevice], String?) {
        let started = ContinuousClock.now
        let manager = AudioManager.shared
        let inputs = manager.inputDevices.filter { !$0.isDefault }
        let outputs = manager.outputDevices.filter { !$0.isDefault }
        let listed = ContinuousClock.now
        let input = inputs.first { $0.id == inputID } ?? manager.defaultInputDevice
        let output = outputs.first { $0.id == outputID } ?? manager.defaultOutputDevice
        if manager.inputDevice.id != input.id { manager.inputDevice = input }
        if manager.outputDevice.id != output.id { manager.outputDevice = output }
        logger.info("Audio route on worker: enumerate \(started.duration(to: listed), privacy: .public), apply \(listed.duration(to: .now), privacy: .public)")
        return (inputs, outputs, output.isDefault ? nil : output.id)
    }
}
