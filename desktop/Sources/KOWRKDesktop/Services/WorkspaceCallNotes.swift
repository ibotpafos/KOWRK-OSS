import AVFoundation
import LiveKit
import Observation
import OSLog

@MainActor
@Observable
final class WorkspaceCallNotes {
    static let automaticKey = "automaticCallNotes"

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "KOWRK", category: "CallNotes")
    private(set) var recording = false
    private(set) var recordingSeconds = 0
    private(set) var captureWarning = false
    var isPaused: Bool { capture != nil && !recording }

    private var monitor: Task<Void, Never>?
    private var usesMicrophone = false
    private var resumedAt = 0.0
    private var repairedTracks: Set<ObjectIdentifier> = []
    private var pendingSeal: Task<Void, Never>?
    private(set) var processing = false
    private(set) var error: String?
    private(set) var folder: URL?
    private(set) var files: CallNotesPipeline.Files?
    private var capture: CallNotesCapture?
    private var attached: [ObjectIdentifier: Renderer] = [:]
    private var latestJob: UUID?
    private var pending: Task<Void, Never>?
    private var lastRecording: CallNotesRecording?

    func start(in room: Room, microphone: Bool) {
        guard !recording, room.connectionState == .connected else { return }
        do {
            if capture == nil {
                capture = try CallNotesCapture()
                recordingSeconds = 0
            }
            error = nil
            recording = true
            resumedAt = capture?.elapsed ?? 0
            sync(in: room, microphone: microphone)
            monitor = Task { [weak self, weak room] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self, let room else { return }
                    self.monitorCapture(in: room)
                }
            }
            Self.logger.info("Capture started or resumed")
        } catch {
            self.error = "Не удалось создать локальную папку записи."
        }
    }

    func pause() {
        capture?.markInterrupted()
        Self.logger.info("Capture paused by user")
        stopCapture()
    }

    private func stopCapture() {
        monitor?.cancel()
        monitor = nil
        recordingSeconds = capture?.recordedSeconds ?? recordingSeconds
        captureWarning = false
        recording = false
        detachTracks()
    }

    func detachTracks() {
        for renderer in attached.values { renderer.detach() }
        attached.removeAll()
        repairedTracks.removeAll()
    }

    func sync(in room: Room, microphone: Bool) {
        usesMicrophone = microphone
        guard recording, let capture, room.connectionState == .connected else { return }
        let participants: [Participant] = (microphone ? [room.localParticipant] : [])
            + room.remoteParticipants.values.sorted { ($0.identity?.stringValue ?? "") < ($1.identity?.stringValue ?? "") }
        var wanted: [ObjectIdentifier: (AudioTrack, TrackPublication, String)] = [:]
        for (index, participant) in participants.enumerated() {
            let name = participant == room.localParticipant ? "Я" : participant.name ?? "Участник \(index + (microphone ? 0 : 1))"
            for publication in participant.audioTracks where publication.source == .microphone && !publication.isMuted {
                guard let track = publication.track as? AudioTrack, !track.isMuted else { continue }
                wanted[ObjectIdentifier(track)] = (track, publication, name)
            }
        }
        for key in attached.keys.filter({ wanted[$0] == nil }) {
            attached.removeValue(forKey: key)?.detach()
            repairedTracks.remove(key)
        }
        for (key, (track, publication, name)) in wanted where attached[key] == nil {
            let vad = CallNotesVAD()
            let file = capture.add(speaker: name, isSpeech: vad.containsSpeech)
            let renderer = Renderer(track: track, publication: publication, file: file, attachedAt: capture.elapsed)
            attached[key] = renderer
            track.add(audioRenderer: renderer)
        }
    }

    private func monitorCapture(in room: Room) {
        guard recording, let capture else { return }
        recordingSeconds = capture.recordedSeconds
        sync(in: room, microphone: usesMicrophone)
        let elapsed = capture.elapsed
        let stale = attached.compactMap { key, renderer -> ObjectIdentifier? in
            let progress = renderer.file.progress
            if progress.stalled(at: elapsed, attachedAt: renderer.attachedAt) { return key }
            if progress.lastFrame != nil { repairedTracks.remove(key) }
            return nil
        }
        let warning = !stale.isEmpty || !repairedTracks.isEmpty || (attached.isEmpty && elapsed - resumedAt >= 5)
        if warning {
            capture.markInterrupted()
            if !captureWarning { Self.logger.warning("Capture missing audio frames") }
        }
        captureWarning = warning
        guard room.connectionState == .connected else { return }
        // One retry for each stalled attachment until it produces audio again.
        for key in stale where repairedTracks.insert(key).inserted {
            attached.removeValue(forKey: key)?.detach()
            Self.logger.info("Reattaching stalled audio renderer")
        }
        if !stale.isEmpty { sync(in: room, microphone: usesMicrophone) }
    }

    func finish() {
        stopCapture()
        guard let capture else { return }
        self.capture = nil
        Self.logger.info("Capture finished")
        let seal = Task.detached(priority: .utility) { Result { try capture.seal() } }
        let earlierSeal = pendingSeal
        pendingSeal = Task {
            await earlierSeal?.value
            _ = await seal.value
        }
        enqueue(folder: capture.folder) { try await seal.value.get() }
    }

    func prepareToQuit() -> Task<Void, Never>? {
        if capture != nil { finish() }
        return pendingSeal
    }

    func retry() {
        guard !processing, let lastRecording else { return }
        enqueue(folder: lastRecording.folder) { lastRecording }
    }

    var canRetry: Bool { error != nil && lastRecording != nil && !processing }

    func clearResult() {
        latestJob = nil
        processing = false
        error = nil
        folder = nil
        files = nil
        lastRecording = nil
    }

    private func enqueue(folder: URL, recording: @escaping @Sendable () async throws -> CallNotesRecording) {
        let previous = pending
        let id = UUID()
        latestJob = id
        lastRecording = nil
        files = nil
        error = nil
        processing = true
        self.folder = folder
        pending = Task { [weak self] in
            await previous?.value
            do {
                let prepared = try await recording()
                if let self, latestJob == id { lastRecording = prepared }
                let result = try await Task.detached(priority: .utility) {
                    try await CallNotesPipeline.run(prepared)
                }.value
                if let self, latestJob == id { files = result }
            } catch {
                if let self, latestJob == id {
                    self.error = error.localizedDescription
                    if !FileManager.default.fileExists(atPath: folder.path) { self.folder = nil }
                }
            }
            if let self, latestJob == id { processing = false }
        }
    }

    private final class Renderer: NSObject, AudioRenderer, Sendable {
        let track: AudioTrack
        let publication: TrackPublication
        let file: CallAudioFile
        let attachedAt: Double

        init(track: AudioTrack, publication: TrackPublication, file: CallAudioFile, attachedAt: Double) {
            self.track = track
            self.publication = publication
            self.file = file
            self.attachedAt = attachedAt
        }

        func render(pcmBuffer: AVAudioPCMBuffer) {
            guard !track.isMuted, !publication.isMuted else { return }
            file.append(pcmBuffer)
        }

        func detach() {
            file.close()
            track.remove(audioRenderer: self)
        }
    }
}
