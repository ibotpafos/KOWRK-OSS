import AppKit
import Observation
import OSLog

@MainActor @Observable
final class WorkspaceCallSounds {
    enum Cue: String, CaseIterable, Identifiable, Sendable {
        case incoming, outgoing, connected, participantJoined, participantLeft, ended

        var id: String { rawValue }

        var title: String {
            switch self {
            case .incoming: "Входящий звонок"
            case .outgoing: "Исходящий вызов"
            case .connected: "Вы подключились"
            case .participantJoined: "Участник подключился"
            case .participantLeft: "Участник вышел"
            case .ended: "Звонок завершён"
            }
        }
    }

    var ringEnabled = UserDefaults.standard.object(forKey: "callRingEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(ringEnabled, forKey: "callRingEnabled")
            restartRing()
        }
    }
    var effectsEnabled = UserDefaults.standard.object(forKey: "callEffectsEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(effectsEnabled, forKey: "callEffectsEnabled")
            if !effectsEnabled { playback.enqueue { $0.effect?.stop() } }
        }
    }
    var volume = UserDefaults.standard.object(forKey: "callSoundsVolume") as? Double ?? 0.5 {
        didSet {
            UserDefaults.standard.set(volume, forKey: "callSoundsVolume")
            let volume = playerVolume
            playback.enqueue {
                $0.ringtone?.volume = volume
                $0.effect?.volume = volume
            }
        }
    }

    private let playback = Playback()
    private var ringCue: Cue?
    var outputDeviceID: String? {
        didSet {
            if outputDeviceID != oldValue { restartRing() }
        }
    }

    private var playerVolume: Float { Float(min(max(volume, 0), 1)) }

    func setRinging(_ cue: Cue?) {
        guard cue != ringCue else { return }
        ringCue = cue
        restartRing()
    }

    private func restartRing() {
        let cue = ringEnabled ? ringCue : nil
        let volume = playerVolume
        let device = outputDeviceID
        playback.enqueue {
            $0.ringtone?.stop()
            $0.ringtone = nil
            guard let cue, let player = $0.player(for: cue, volume: volume, device: device) else { return }
            player.loops = true
            $0.ringtone = player
            _ = $0.start(player)
        }
    }

    func play(_ cue: Cue) {
        guard effectsEnabled else { return }
        playEffect(cue, restart: false)
    }

    func preview(_ cue: Cue) {
        playEffect(cue, restart: true)
    }

    private func playEffect(_ cue: Cue, restart: Bool) {
        let volume = playerVolume
        let device = outputDeviceID
        playback.enqueue {
            guard restart || $0.currentCue != cue || $0.effect?.isPlaying != true else { return }
            let started = ContinuousClock.now
            guard let player = $0.player(for: cue, volume: volume, device: device) else { return }
            $0.effect?.stop()
            $0.currentCue = cue
            $0.effect = player
            let playing = $0.start(player)
            if cue == .ended {
                Playback.logger.info("Call exit sound on worker: \(started.duration(to: .now), privacy: .public), playback started \(playing, privacy: .public)")
            }
        }
    }

    // The sound objects and all their operations stay on this serial queue.
    private final class Playback: @unchecked Sendable {
        static let logger = Logger(subsystem: "ru.generaldigits.kowrk", category: "Call")
        private let queue = DispatchQueue(label: "kowrk.call.sounds", qos: .userInitiated)
        var ringtone: NSSound?
        var effect: NSSound?
        var currentCue: Cue?

        func enqueue(_ action: @escaping @Sendable (Playback) -> Void) {
            queue.async { action(self) }
        }

        func start(_ player: NSSound) -> Bool {
            if player.play() { return true }
            guard player.playbackDeviceIdentifier != nil else { return false }
            player.playbackDeviceIdentifier = nil
            return player.play()
        }

        func player(for cue: Cue, volume: Float, device: String?) -> NSSound? {
            guard let url = Bundle.main.url(forResource: cue.rawValue, withExtension: "caf", subdirectory: "CallSounds"),
                  let player = NSSound(contentsOf: url, byReference: false) else { return nil }
            player.volume = volume
            player.playbackDeviceIdentifier = device
            return player
        }
    }
}
