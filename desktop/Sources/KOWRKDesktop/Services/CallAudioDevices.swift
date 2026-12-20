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
    private weak var sounds: WorkspaceCallSounds?
    private(set) var inputs: [AudioDevice] = []
    private(set) var outputs: [AudioDevice] = []

    var inputID = UserDefaults.standard.string(forKey: "callInputDevice") ?? "" {
        didSet {
            guard inputID != oldValue else { return }
            UserDefaults.standard.set(inputID, forKey: "callInputDevice")
            Task { await refresh(input: inputID) }
        }
    }
    var outputID = UserDefaults.standard.string(forKey: "callOutputDevice") ?? "" {
        didSet {
            guard outputID != oldValue else { return }
            UserDefaults.standard.set(outputID, forKey: "callOutputDevice")
            Task { await refresh(output: outputID) }
        }
    }

    init(sounds: WorkspaceCallSounds) {
        self.sounds = sounds
        manager.onDeviceUpdate = { [weak self] _ in
            DiagnosticLog.shared.record(.audioDeviceChanged)
            Task { @MainActor in
                // Core Audio can publish intermediate Bluetooth input/output lists.
                self?.routeRefresh.schedule(after: CallHandoff.audioRouteDelay) { [weak self] in
                    // Re-entering the WebRTC device setters while Core Audio changes
                    // Bluetooth profiles can deadlock the audio engine and room cleanup.
                    Task { await self?.refresh() }
                }
            }
        }
        Task { await prepareForCall() }
    }

    func prepareForCall() async {
        await refresh(input: inputID, output: outputID)
    }

    private func refresh(input: String? = nil, output: String? = nil) async {
        let selectedOutput = outputID
        let (inputs, outputs) = await withCheckedContinuation { continuation in
            routeQueue.async {
                continuation.resume(returning: Self.readRoute(inputID: input, outputID: output))
            }
        }
        self.inputs = inputs
        self.outputs = outputs
        if selectedOutput == outputID {
            sounds?.outputDeviceID = outputs.first { $0.id == selectedOutput }?.id
        }
    }

    nonisolated private static func readRoute(inputID: String?, outputID: String?) -> ([AudioDevice], [AudioDevice]) {
        let started = ContinuousClock.now
        let manager = AudioManager.shared
        let inputs = manager.inputDevices.filter { !$0.isDefault }
        let outputs = manager.outputDevices.filter { !$0.isDefault }
        let listed = ContinuousClock.now
        if let inputID {
            let input = inputs.first { $0.id == inputID } ?? manager.defaultInputDevice
            if manager.inputDevice.id != input.id { manager.inputDevice = input }
        }
        if let outputID {
            let output = outputs.first { $0.id == outputID } ?? manager.defaultOutputDevice
            if manager.outputDevice.id != output.id { manager.outputDevice = output }
        }
        logger.info("Audio route on worker: enumerate \(started.duration(to: listed), privacy: .public), apply \(listed.duration(to: .now), privacy: .public)")
        return (inputs, outputs)
    }
}
