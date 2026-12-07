import AppKit
import Observation

@MainActor @Observable
final class WorkspaceCallSounds {
    enum Cue: String, CaseIterable, Identifiable {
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
            if !effectsEnabled { effect?.stop() }
        }
    }
    var volume = UserDefaults.standard.object(forKey: "callSoundsVolume") as? Double ?? 0.5 {
        didSet {
            UserDefaults.standard.set(volume, forKey: "callSoundsVolume")
            ringtone?.volume = playerVolume
            effect?.volume = playerVolume
        }
    }

    private var ringtone: NSSound?
    private var effect: NSSound?
    private var currentCue: Cue?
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
        ringtone?.stop()
        ringtone = nil
        guard let ringCue, ringEnabled, let player = player(for: ringCue) else { return }
        player.loops = true
        ringtone = player
        start(player)
    }

    func play(_ cue: Cue) {
        guard effectsEnabled, currentCue != cue || effect?.isPlaying != true else { return }
        preview(cue)
    }

    func preview(_ cue: Cue) {
        guard let player = player(for: cue) else { return }
        effect?.stop()
        currentCue = cue
        effect = player
        start(player)
    }

    private func start(_ player: NSSound) {
        if !player.play(), player.playbackDeviceIdentifier != nil {
            player.playbackDeviceIdentifier = nil
            _ = player.play()
        }
    }

    private func player(for cue: Cue) -> NSSound? {
        guard let url = Bundle.main.url(forResource: cue.rawValue, withExtension: "caf", subdirectory: "CallSounds"),
              let player = NSSound(contentsOf: url, byReference: false) else { return nil }
        player.volume = playerVolume
        player.playbackDeviceIdentifier = outputDeviceID
        return player
    }
}
