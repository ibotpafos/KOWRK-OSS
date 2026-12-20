import AVFoundation
import Observation

@MainActor @Observable
final class VoiceRecorder {
    private var recorder: AVAudioRecorder?
    private var meter: Task<Void, Never>?
    @ObservationIgnored private var samples: [UInt8] = []
    @ObservationIgnored private var measuredDuration: TimeInterval = 0
    private(set) var startedAt: Date?
    private(set) var requesting = false
    private(set) var liveLevels: [UInt8] = []

    func start(ready: @escaping (ComposerAttachment) -> Void) async throws {
        guard !requesting, recorder == nil else { return }
        requesting = true
        defer { requesting = false }
        let allowed = await MediaPermission.allowed(.audio)
        try Task.checkCancellation()
        guard allowed else { throw CocoaError(.fileReadNoPermission, userInfo: [
            NSLocalizedDescriptionKey: "Разрешите Коврику доступ к микрофону в настройках macOS"
        ]) }
        let url = FileManager.default.temporaryDirectory.appending(path: "kowrk-\(UUID()).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000
        ]
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.isMeteringEnabled = true
        guard recorder.record(forDuration: 300) else {
            try? FileManager.default.removeItem(at: url)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "Не удалось начать запись"])
        }
        self.recorder = recorder
        startedAt = .now
        meter = Task { [weak self] in
            while !Task.isCancelled {
                if self?.sample() != true {
                    if let recording = self?.finish() { ready(recording) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func sample() -> Bool {
        guard let recorder, recorder.isRecording else { return false }
        recorder.updateMeters()
        let power = recorder.averagePower(forChannel: 0)
        let level = power.isFinite ? max(0, min(1, (power + 55) / 55)) : 0
        measuredDuration = max(measuredDuration, recorder.currentTime)
        let slot = min(5_999, Int(measuredDuration * 20))
        if slot >= samples.count {
            samples.append(contentsOf: repeatElement(0, count: slot + 1 - samples.count))
        }
        samples[slot] = max(samples[slot], UInt8((level * 255).rounded()))
        let recent = Array(samples.suffix(64))
        if recent != liveLevels { liveLevels = recent }
        return true
    }

    func finish() -> ComposerAttachment? {
        meter?.cancel()
        meter = nil
        guard let recorder else { return nil }
        _ = sample()
        let waveform = VoiceWaveform.recording(samples, seconds: measuredDuration)
        recorder.stop()
        self.recorder = nil
        startedAt = nil
        samples.removeAll(keepingCapacity: true)
        liveLevels = []
        measuredDuration = 0
        return ComposerAttachment(url: recorder.url, voice: true, waveform: waveform)
    }

    func cancel() { _ = finish() }
}

@MainActor @Observable
final class VoicePlayback {
    private var player: AVAudioPlayer?
    private var completion: Task<Void, Never>?
    private var temporary: URL?
    private(set) var playing: String?

    var progress: Double {
        guard let player, player.duration > 0 else { return 0 }
        return min(1, max(0, player.currentTime / player.duration))
    }

    func play(_ url: URL, id: String, removeAfterward: Bool = false) throws {
        stop()
        if removeAfterward { temporary = url }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            guard player.play() else { throw CocoaError(.fileReadCorruptFile) }
            self.player = player
            playing = id
            completion = Task { [weak self] in
                try? await Task.sleep(for: .seconds(player.duration))
                if !Task.isCancelled { self?.stop() }
            }
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        completion?.cancel()
        completion = nil
        player?.stop()
        player = nil
        playing = nil
        if let temporary { try? FileManager.default.removeItem(at: temporary) }
        temporary = nil
    }
}
