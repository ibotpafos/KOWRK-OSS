import AVFoundation
import LiveKit
import Observation
import OSLog

@MainActor
@Observable
final class WorkspaceCall: NSObject {
    struct VideoPin {
        let participant: Participant.Identity
        let source: Track.Source
        let track: Track.Sid
    }

    private static let logger = Logger(subsystem: "ru.generaldigits.kowrk", category: "Call")
    let sounds: WorkspaceCallSounds
    let audioDevices: CallAudioDevices
    let notes = WorkspaceCallNotes()

    override init() {
        let sounds = WorkspaceCallSounds()
        self.sounds = sounds
        audioDevices = CallAudioDevices(sounds: sounds)
        super.init()
    }

    private let denoise = MicDenoise()
    var showsStage = false
    var pinnedVideo: VideoPin?
    private(set) var conversationID: String?
    private(set) var room: Room?
    private(set) var connectedAt: Date?
    private(set) var reconnecting = false
    private(set) var encrypted = false
    private(set) var verifiedRemoteMedia = false
    private(set) var encryptionWarning: String?
    private var mediaKey: Data?
    private(set) var microphone = false
    private(set) var camera = false
    private(set) var sharing = false
    private(set) var sharingAudio = false
    private(set) var busy = false
    var error: String?

    private(set) var attempt: String?
    private var suppressRecordingMic = false
    private var startsMuted = false
    private var startsVideo = false
    var onLeave: ((Bool) -> Void)?
    private(set) var phoneTransfer: IPhoneCallTransfer?
    private(set) var phoneTransferRequest: String?
    private(set) var phoneTransferError: String?
    var onPhoneTransferNeeded: (() -> Void)?
    private var previousPhoneTransfer: IPhoneCallTransfer?
    private var phoneReturn: (identity: String, complete: () -> Void)?
    private var phoneReturnDeadline: Task<Void, Never>?
    var returningToMac: Bool { phoneReturn != nil }
    private var phoneHandoffActivity: NSUserActivity?
    private var phoneHandoffRefresh: Task<Void, Never>?
    var onPeerLeft: (() -> Void)?
    private var connection: Task<Void, Never>?
    private var operation: Task<Void, Never>?
    private var screenCapture: CallScreenCapture?
    private var cleanup: Task<Void, Never>?
    private let peerReturn = CallHandoff()
    private var screenAudioTrack: LocalAudioTrack?

    var mediaReady: Bool { connection == nil && !busy }

    private static func flag(_ key: String, fallback: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? fallback
    }

    private var rnnoise = false
    private var captureOptions = AudioCaptureOptions()

    private func loadAudioSettings() {
        rnnoise = Self.flag("micRNNoise", fallback: CallAudioDefaults.rnnoise)
        captureOptions = AudioCaptureOptions(
            echoCancellation: Self.flag("micEchoCancellation", fallback: CallAudioDefaults.echoCancellation),
            autoGainControl: Self.flag("micAutoGain", fallback: CallAudioDefaults.autoGain),
            noiseSuppression: !rnnoise
                && Self.flag("micNoiseSuppression", fallback: CallAudioDefaults.noiseSuppression),
            highpassFilter: Self.flag("micHighpass", fallback: CallAudioDefaults.highpass))
    }

    private func applyDenoise() {
        AudioManager.shared.capturePostProcessingDelegate = rnnoise && microphone && screenAudioTrack == nil ? denoise : nil
    }

    private func prepareScreenAudio(in room: Room) async throws {
        guard let track = room.localParticipant.audioTracks.first(where: { $0.source == .microphone })?.track as? LocalAudioTrack else {
            throw CocoaError(.featureUnsupported)
        }
        let processing = screenAudioProcessing(true)
        try await Task.detached(priority: .userInitiated) {
            try track.setAudioProcessingOptions(processing)
            AudioManager.shared.capturePostProcessingDelegate = nil
        }.value
        try Task.checkCancellation()
        screenAudioTrack = track
    }

    private func screenAudioProcessing(_ enabled: Bool) -> AudioProcessingOptions {
        // Keep the live microphone on the software path when restoring its effects.
        AudioProcessingOptions(
            echoCancellation: captureOptions.echoCancellation,
            autoGainControl: !enabled && captureOptions.autoGainControl,
            noiseSuppression: !enabled && captureOptions.noiseSuppression,
            highpassFilter: !enabled && captureOptions.highpassFilter,
            echoCancellationMode: .software,
            autoGainControlMode: .software,
            noiseSuppressionMode: .software)
    }

    private func forwardScreenAudio(_ enabled: Bool) async {
        guard let capture = screenCapture else { return }
        await capture.setAudioForwarding(enabled)
        if screenCapture === capture { sharingAudio = enabled }
    }

    func applyOutputVolume() {
        guard let room else { return }
        let volume = UserDefaults.standard.object(forKey: "callOutputVolume") as? Double
            ?? CallAudioDefaults.outputVolume
        for participant in room.remoteParticipants.values {
            for publication in participant.audioTracks {
                (publication.track as? RemoteAudioTrack)?.volume = volume
            }
        }
    }

    func begin(_ id: String, muted: Bool, video: Bool = false, requestID: String? = nil,
               mediaKey: Data? = nil) -> String? {
        guard conversationID == nil else { return nil }
        DiagnosticLog.shared.record(.callStarted)
        let request = requestID ?? UUID().uuidString
        error = nil
        self.mediaKey = mediaKey
        encrypted = mediaKey != nil
        conversationID = id
        showsStage = true
        attempt = request
        startsMuted = muted
        startsVideo = video
        return request
    }

    func receiveTicket(_ event: CoreEvent, onMicrophone: (() -> Void)? = nil) {
        guard let attempt, event.request_id == attempt, room == nil else { return }
        guard let url = event.call_url, let token = event.call_token else {
            leave()
            error = event.message ?? "Не удалось войти в звонок"
            return
        }
        let ticketEncrypted = event.encrypted == true
        guard encrypted == ticketEncrypted, !encrypted || mediaKey != nil else {
            stopForEncryption("Сервер не подтвердил сквозное шифрование.")
            return
        }
        let encryption = mediaKey.map(ProtectedMedia.options(for:))
        mediaKey = nil
        loadAudioSettings()
        let room = Room()
        room.add(delegate: self)
        self.room = room
        let (muted, video) = (startsMuted, startsVideo)
        let previousCleanup = cleanup
        connection = Task {
            defer { if self.room === room { connection = nil } }
            do {
                await previousCleanup?.value
                try Task.checkCancellation()
                await audioDevices.prepareForCall()
                try Task.checkCancellation()
                let voiceEncoding = AudioEncoding(maxBitrate: AudioEncoding.presetMusic.maxBitrate,
                                                  bitratePriority: .high, networkPriority: .high)
                // Leave time for the final full join within the server's 30 s lone-peer grace,
                // even if a quick attempt stalls waiting for the join response.
                try await room.connect(url: url, token: token,
                                       connectOptions: ConnectOptions(autoSubscribe: !encrypted,
                                                                      reconnectAttempts: 10,
                                                                      reconnectMaxDelay: 1.5,
                                                                      isDscpEnabled: true),
                                       roomOptions: RoomOptions(defaultAudioPublishOptions: AudioPublishOptions(encoding: voiceEncoding,
                                                                                                                          dtx: !returningToMac, red: !encrypted),
                                                                adaptiveStream: true, dynacast: true,
                                                                encryptionOptions: encryption))
                try Task.checkCancellation()
                guard CallEncryptionKey.permitsMedia(expectedEncrypted: encrypted, ticketEncrypted: ticketEncrypted,
                                                     room: room.name),
                      !encrypted || room.e2eeManager != nil else {
                    stopForEncryption("Комната не подтвердила сквозное шифрование.")
                    return
                }
                if encrypted {
                    ProtectedMedia.disableServerFrames(in: room)
                }
                connectedAt = Date()
                if encrypted {
                    for publication in room.remoteParticipants.values.flatMap({ $0.trackPublications.values }) {
                        if let remote = publication as? RemoteTrackPublication { await acceptProtectedTrack(remote, in: room) }
                    }
                    try Task.checkCancellation()
                }
                DiagnosticLog.shared.record(.callConnected)
                if !encrypted, UserDefaults.standard.bool(forKey: WorkspaceCallNotes.automaticKey) {
                    notes.start(in: room, microphone: microphone && !suppressRecordingMic)
                }
                applyOutputVolume()
                applyDenoise()
                sounds.play(.connected)
                if !muted, await MediaPermission.allowed(.audio) {
                    try Task.checkCancellation()
                    do {
                        try await room.localParticipant.setMicrophone(enabled: true, captureOptions: self.captureOptions)
                        if self.room === room {
                            microphone = true
                            self.applyDenoise()
                            self.syncRecording(in: room)
                        }
                    } catch {
                        if self.room === room { self.error = "Не удалось включить микрофон" }
                    }
                } else if !muted, self.room === room {
                    error = "Разрешите Коврику доступ к микрофону в настройках macOS"
                }
                if self.room === room, !returningToMac {
                    if let onMicrophone {
                        guard microphone else {
                            let message = error
                            leave(transferred: true)
                            error = message
                            return
                        }
                        onMicrophone()
                    }
                    onPhoneTransferNeeded?()
                }
                if video {
                    do { try await setCamera(true, in: room) }
                    catch {
                        if self.room === room { self.error = "Не удалось включить камеру" }
                    }
                }
            } catch {
                if self.room === room {
                    leave()
                    self.error = "Не удалось подключиться к звонку"
                }
            }
        }
    }

    private func stopForEncryption(_ message: String) {
        leave()
        error = message
    }

    private func acceptProtectedTrack(_ publication: RemoteTrackPublication, in room: Room) async {
        guard self.room === room, encrypted, connectedAt != nil else { return }
        guard publication.encryptionType == .gcm else {
            // A transfer candidate must not disconnect the protected call by publishing plaintext.
            return
        }
        do { try await publication.set(subscribed: true) }
        catch {
            if self.room === room { encryptionWarning = "Не удалось получить защищённый поток." }
        }
    }

    func startRecording() {
        guard !encrypted, let room, connectedAt != nil else { return }
        notes.start(in: room, microphone: microphone && !suppressRecordingMic)
    }

    private func syncRecording(in room: Room) {
        guard self.room === room else { return }
        notes.sync(in: room, microphone: microphone && !suppressRecordingMic)
    }

    func beginPhoneTransfer() -> String? {
        guard !returningToMac, room?.connectionState == .connected, phoneTransferRequest == nil,
              phoneTransfer?.isExpired != false else { return nil }
        let request = UUID().uuidString
        phoneTransferRequest = request
        phoneTransferError = nil
        return request
    }

    func phoneTransferFailed(_ message: String = "Не удалось создать QR-код") {
        phoneTransferRequest = nil
        phoneTransferError = message
        if phoneTransfer?.isExpired == true {
            phoneHandoffActivity?.invalidate()
            phoneHandoffActivity = nil
        }
        refreshPhoneHandoff(after: .seconds(15))
    }

    func receivePhoneTransfer(_ event: CoreEvent) {
        guard let phoneTransferRequest, event.request_id == phoneTransferRequest else { return }
        guard let rawURL = event.call_url, let url = URL(string: rawURL),
              let identity = event.handoff_identity,
              let expires = event.handoff_expires_in, (1...120).contains(expires) else {
            phoneTransferFailed(event.message ?? "Не удалось создать QR-код")
            return
        }
        previousPhoneTransfer = phoneTransfer
        phoneTransfer = IPhoneCallTransfer(url: url, identity: identity,
                                           expires: ContinuousClock.now + .seconds(expires))
        self.phoneTransferRequest = nil
        if url.scheme == "https" {
            let activity = phoneHandoffActivity ?? NSUserActivity(activityType: "ru.generaldigits.kowrk.call")
            activity.title = "Продолжить звонок в Коврике"
            activity.isEligibleForHandoff = true
            activity.isEligibleForSearch = false
            activity.isEligibleForPublicIndexing = false
            activity.webpageURL = url
            activity.needsSave = true
            phoneHandoffActivity = activity
            activity.becomeCurrent()
        }
        refreshPhoneHandoff(after: .seconds(expires))
    }

    private func refreshPhoneHandoff(after delay: Duration) {
        phoneHandoffRefresh?.cancel()
        phoneHandoffRefresh = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.onPhoneTransferNeeded?()
        }
    }

    func waitForPhoneReturn(_ identity: String, complete: @escaping () -> Void) {
        phoneReturn = (identity, complete)
        phoneReturnDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            self?.stopForEncryption("Не удалось подтвердить перенос. Оставьте Safari открытым и проверьте общий код.")
        }
    }

    private func isPhoneTransfer(_ identity: String) -> Bool {
        [phoneTransfer, previousPhoneTransfer].contains {
            $0?.matches(identity, microphone: true, now: ContinuousClock.now) == true
        }
    }

    func leave() { leave(transferred: false) }

    private func leave(transferred: Bool) {
        let started = ContinuousClock.now
        notes.finish()
        let finishedNotes = ContinuousClock.now
        if conversationID != nil {
            DiagnosticLog.shared.record(.callEnded)
            onLeave?(transferred)
        }
        phoneHandoffActivity?.invalidate()
        phoneHandoffActivity = nil
        phoneHandoffRefresh?.cancel()
        phoneHandoffRefresh = nil
        phoneReturnDeadline?.cancel()
        phoneReturnDeadline = nil
        phoneReturn = nil
        previousPhoneTransfer = nil
        phoneTransfer = nil
        phoneTransferRequest = nil
        phoneTransferError = nil
        let oldRoom = room
        let wasConnected = connectedAt != nil
        let connecting = connection
        let changing = operation
        let capture = screenCapture
        sharingAudio = false
        room = nil
        connectedAt = nil
        reconnecting = false
        encrypted = false
        verifiedRemoteMedia = false
        encryptionWarning = nil
        mediaKey = nil
        attempt = nil
        conversationID = nil
        showsStage = false
        pinnedVideo = nil
        peerReturn.cancel()
        connection = nil
        operation = nil
        screenCapture = nil
        microphone = false
        screenAudioTrack = nil
        suppressRecordingMic = false
        camera = false
        sharing = false
        busy = false
        connecting?.cancel()
        changing?.cancel()
        if wasConnected {
            let beforeSound = ContinuousClock.now
            sounds.play(.ended)
            let afterSound = ContinuousClock.now
            Self.logger.info("Call exit on main actor: notes \(started.duration(to: finishedNotes), privacy: .public), state \(finishedNotes.duration(to: beforeSound), privacy: .public), queue sound \(beforeSound.duration(to: afterSound), privacy: .public)")
        }
        if let oldRoom {
            oldRoom.remove(delegate: self)
            let previousCleanup = cleanup
            cleanup = Task {
                await previousCleanup?.value
                let cleanupStarted = ContinuousClock.now
                await capture?.stop()
                let stoppedCapture = ContinuousClock.now
                await oldRoom.disconnect()
                let disconnected = ContinuousClock.now
                await connecting?.value
                await changing?.value
                await Task.detached { AudioManager.shared.capturePostProcessingDelegate = nil }.value
                if wasConnected {
                    Self.logger.info("Call media cleanup: capture \(cleanupStarted.duration(to: stoppedCapture), privacy: .public), LiveKit \(stoppedCapture.duration(to: disconnected), privacy: .public), remaining work \(disconnected.duration(to: .now), privacy: .public)")
                }
            }
        }
    }

    func toggleMicrophone() {
        changeMedia("Не удалось изменить состояние микрофона") { room in
            let enabled = !self.microphone
            if enabled, !(await MediaPermission.allowed(.audio)) {
                self.error = "Разрешите Коврику доступ к микрофону в настройках macOS"
                return
            }
            try Task.checkCancellation()
            let wasSharingAudio = self.sharingAudio
            if !enabled {
                await self.forwardScreenAudio(false)
                guard self.room === room else { return }
                self.suppressRecordingMic = true
                self.syncRecording(in: room)
            }
            defer {
                if self.room === room {
                    self.suppressRecordingMic = false
                    self.syncRecording(in: room)
                }
            }
            do {
                try await room.localParticipant.setMicrophone(enabled: enabled, captureOptions: self.captureOptions)
            } catch {
                if self.room === room, wasSharingAudio { await self.forwardScreenAudio(true) }
                throw error
            }
            guard self.room === room else { return }
            self.microphone = enabled
            self.applyDenoise()
            if enabled, self.screenCapture?.includesAudio == true {
                try await self.prepareScreenAudio(in: room)
                await self.forwardScreenAudio(true)
            }
        }
    }

    func toggleCamera() {
        changeMedia("Не удалось включить камеру") { room in
            try await self.setCamera(!self.camera, in: room)
        }
    }

    private func setCamera(_ enabled: Bool, in room: Room) async throws {
        try Task.checkCancellation()
        if enabled, !(await MediaPermission.allowed(.video)) {
            if self.room === room { error = "Разрешите Коврику доступ к камере в настройках macOS" }
            return
        }
        try Task.checkCancellation()
        try await room.localParticipant.setCamera(
            enabled: enabled,
            captureOptions: CameraCaptureOptions(dimensions: .h720_169, fps: 24),
            publishOptions: VideoPublishOptions(
                encoding: VideoEncoding(maxBitrate: 1_200_000, maxFps: 24),
                simulcastLayers: [.presetH180_169],
                preferredCodec: .h264))
        if self.room === room { camera = enabled }
    }

    func shareScreen(includesAudio: Bool) {
        guard !includesAudio || microphone else { return }
        changeMedia("Не удалось начать показ экрана") { room in
            let smooth = UserDefaults.standard.bool(forKey: "screenShare60FPS")
            let fps = smooth ? 60 : 30
            let track = await LocalVideoTrack.createBufferTrack(options: BufferCaptureOptions(fps: fps))
            try Task.checkCancellation()
            guard let capturer = track.capturer as? BufferCapturer else { throw CocoaError(.featureUnsupported) }
            let capture = CallScreenCapture(capturer: capturer, includesAudio: includesAudio) { [weak self] in
                guard let self else { return }
                let pending = self.operation
                let activeCapture = self.screenCapture
                Task {
                    await pending?.value
                    if self.screenCapture === activeCapture { self.stopSharing() }
                }
            }
            self.screenCapture = capture
            do {
                if let filter = await capture.pick() {
                    try Task.checkCancellation()
                    // Switch the microphone to software processing before system audio capture.
                    if includesAudio { try await self.prepareScreenAudio(in: room) }
                    try Task.checkCancellation()
                    try await capture.start(filter, fps: fps)
                    try Task.checkCancellation()
                    try await room.localParticipant.publish(
                        videoTrack: track,
                        options: VideoPublishOptions(
                            screenShareEncoding: VideoEncoding(maxBitrate: smooth ? 4_000_000 : 2_500_000, maxFps: fps),
                            simulcast: false,
                            preferredCodec: .h264))
                    try Task.checkCancellation()
                    if self.room === room {
                        await self.forwardScreenAudio(includesAudio)
                        if self.room === room { self.sharing = true }
                    }
                    return
                }
            } catch {
                await self.clearScreenCapture(capture, in: room)
                throw error
            }
            await self.clearScreenCapture(capture, in: room)
        }
    }

    func stopSharing() {
        changeMedia("Не удалось остановить показ экрана", requiresConnection: false) { room in
            guard self.room === room else { return }
            self.sharing = false
            if let capture = self.screenCapture { await self.clearScreenCapture(capture, in: room) }
            guard self.room === room, room.connectionState == .connected else { return }
            try await room.localParticipant.setScreenShare(enabled: false)
        }
    }

    private func clearScreenCapture(_ capture: CallScreenCapture, in room: Room) async {
        guard screenCapture === capture else { return }
        sharingAudio = false
        screenCapture = nil
        await capture.stop()
        guard self.room === room, let track = screenAudioTrack else { return }
        screenAudioTrack = nil
        let processing = screenAudioProcessing(false)
        let denoise = rnnoise && microphone ? denoise : nil
        do {
            try await Task.detached(priority: .userInitiated) {
                defer { AudioManager.shared.capturePostProcessingDelegate = denoise }
                try track.setAudioProcessingOptions(processing)
            }.value
        } catch {
            if self.room === room { self.error = "Не удалось восстановить обработку микрофона" }
        }
    }

    private func changeMedia(_ failure: String, requiresConnection: Bool = true,
                             action: @escaping @MainActor (Room) async throws -> Void) {
        guard let room, connection == nil, !busy,
              !requiresConnection || room.connectionState == .connected else { return }
        busy = true
        error = nil
        operation = Task {
            do { try await action(room) } catch {
                if self.room === room { self.error = failure }
            }
            if self.room === room {
                busy = false
                operation = nil
            }
        }
    }
    private func waitForPeer(in room: Room) {
        guard self.room === room, connectedAt != nil, room.connectionState == .connected,
              room.remoteParticipants.isEmpty else { return }
        // A media departure is not a hangup. Explicit hangup still arrives through the workspace API.
        peerReturn.schedule(after: CallHandoff.peerReturnDelay) { [weak self, weak room] in
            guard let self, let room, self.room === room, room.connectionState == .connected,
                  room.remoteParticipants.isEmpty else { return }
            onPeerLeft?()
        }
    }
}

extension WorkspaceCall: RoomDelegate {
    nonisolated func room(_ room: Room, participant: RemoteParticipant, didPublishTrack publication: RemoteTrackPublication) {
        Task { @MainActor [weak self] in await self?.acceptProtectedTrack(publication, in: room) }
    }

    nonisolated func room(_ room: Room, trackPublication: TrackPublication, didUpdateE2EEState state: E2EEState) {
        Task { @MainActor [weak self] in
            guard let self, self.room === room, encrypted else { return }
            if trackPublication is LocalTrackPublication, state == .encryption_failed || state == .internal_error {
                stopForEncryption("Шифрование исходящего потока остановилось.")
                return
            }
            guard trackPublication is RemoteTrackPublication else { return }
            switch state {
            case .ok, .key_ratcheted:
                if state == .ok, trackPublication.source == .microphone,
                   trackPublication.encryptionType == .gcm,
                   room.connectionState == .connected,
                   room.remoteParticipants.values.contains(where: { participant in
                       participant.trackPublications[trackPublication.sid] === trackPublication
                           && participant.identity.map { self.isPhoneTransfer($0.stringValue) } == true
                   }) {
                    leave(transferred: true)
                    return
                }
                verifiedRemoteMedia = true
                encryptionWarning = nil
            case .missing_key, .decryption_failed:
                verifiedRemoteMedia = false
                encryptionWarning = "Не удалось расшифровать звук или видео. Сверьте общий код."
            case .internal_error:
                verifiedRemoteMedia = false
                encryptionWarning = "Ошибка сквозного шифрования."
            default: break
            }
        }
    }

    nonisolated func room(_ room: Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        Task { @MainActor [weak self] in
            guard let self, self.room === room else { return }
            if !encrypted, room.connectionState == .connected, let identity = participant.identity,
               room.remoteParticipants[identity] === participant,
               publication.source == .microphone, publication.track != nil, isPhoneTransfer(identity.stringValue) {
                leave(transferred: true)
                return
            }
            applyOutputVolume()
            syncRecording(in: room)
        }
    }

    nonisolated func room(_ room: Room, participant: RemoteParticipant, didUnsubscribeTrack publication: RemoteTrackPublication) {
        Task { @MainActor [weak self] in self?.syncRecording(in: room) }
    }

    nonisolated func room(_ room: Room, participant: LocalParticipant, didPublishTrack publication: LocalTrackPublication) {
        Task { @MainActor [weak self] in
            guard let self, self.room === room else { return }
            if encrypted, publication.encryptionType != .gcm {
                stopForEncryption("Исходящий поток не был зашифрован.")
                return
            }
            // A full reconnect can republish a stopped screen track after the connection is restored.
            if publication.source == .screenShareVideo, screenCapture?.owns(publication.track) != true,
               participant.videoTracks.contains(where: { $0 === publication }) {
                do {
                    try await participant.unpublish(publication: publication)
                } catch {
                    if self.room === room { self.error = "Не удалось остановить показ экрана" }
                }
                return
            }
            syncRecording(in: room)
        }
    }

    nonisolated func room(_ room: Room, participant: LocalParticipant, didUnpublishTrack publication: LocalTrackPublication) {
        Task { @MainActor [weak self] in self?.syncRecording(in: room) }
    }

    nonisolated func room(_ room: Room, participant: RemoteParticipant, didUnpublishTrack publication: RemoteTrackPublication) {
        Task { @MainActor [weak self] in self?.refreshVideoPin(in: room) }
    }

    nonisolated func room(_ room: Room, participant: Participant, trackPublication: TrackPublication, didUpdateIsMuted isMuted: Bool) {
        Task { @MainActor [weak self] in
            self?.refreshVideoPin(in: room)
            self?.syncRecording(in: room)
        }
    }

    nonisolated func room(_ room: Room, participantDidConnect participant: RemoteParticipant) {
        Task { @MainActor [weak self] in
            guard let self, self.room === room else { return }
            peerReturn.cancel()
            applyOutputVolume()
        }
        playParticipantCue(.participantJoined, in: room)
    }

    nonisolated func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) {
        playParticipantCue(.participantLeft, in: room)
        Task { @MainActor [weak self] in
            guard let self, self.room === room else { return }
            refreshVideoPin(in: room)
            // Safari only leaves automatically after decrypting this Mac's microphone.
            if let transfer = phoneReturn, participant.identity?.stringValue == transfer.identity {
                phoneReturn = nil
                phoneReturnDeadline?.cancel()
                phoneReturnDeadline = nil
                transfer.complete()
                onPhoneTransferNeeded?()
            }
            syncRecording(in: room)
            waitForPeer(in: room)
        }
    }

    nonisolated func room(_ room: Room, didUpdateConnectionState state: ConnectionState, from _: ConnectionState) {
        guard state == .disconnected else { return }
        Task { @MainActor [weak self] in
            guard let self, self.room === room, room.connectionState == .disconnected, connectedAt != nil else { return }
            let reason = room.disconnectError?.type.description ?? "unspecified"
            DiagnosticLog.shared.record(.callDisconnected)
            Self.logger.info("LiveKit room disconnected: \(reason, privacy: .public)")
            leave()
            error = "Соединение со звонком прервано"
        }
    }

    nonisolated func room(_ room: Room, didStartReconnectWithMode _: ReconnectMode) {
        Task { @MainActor [weak self] in
            guard let self, self.room === room else { return }
            if encrypted {
                // shortcut: full reconnect can reinstall the SDK's server-injected-frame trailer;
                // start a new protected call until the SDK can disable it on every join.
                stopForEncryption("Соединение прервано. Начните новый защищённый звонок.")
                return
            }
            peerReturn.cancel()
            reconnecting = true
            DiagnosticLog.shared.record(.callReconnecting)
            notes.detachTracks()
        }
    }

    nonisolated func room(_ room: Room, didCompleteReconnectWithMode _: ReconnectMode) {
        Task { @MainActor [weak self] in
            guard let self, self.room === room else { return }
            reconnecting = false
            refreshVideoPin(in: room, afterReconnect: true)
            if !sharing, screenCapture == nil, room.localParticipant.videoTracks.contains(where: { $0.source == .screenShareVideo }) {
                stopSharing()
            }
            onPhoneTransferNeeded?()
            DiagnosticLog.shared.record(.callReconnected)
            syncRecording(in: room)
            waitForPeer(in: room)
        }
    }

    private func refreshVideoPin(in room: Room, afterReconnect: Bool = false) {
        guard self.room === room, room.connectionState == .connected, !reconnecting, let pin = pinnedVideo else { return }
        let publications = room.remoteParticipants[pin.participant]?.videoTracks.filter {
            $0.source == pin.source && !$0.isMuted
        } ?? []
        if publications.contains(where: { $0.sid == pin.track }) { return }
        // A rejoin may replace the track SID before video subscription resumes.
        if afterReconnect, publications.count == 1, let publication = publications.first {
            pinnedVideo = VideoPin(participant: pin.participant, source: pin.source, track: publication.sid)
        } else {
            pinnedVideo = nil
        }
    }

    private nonisolated func playParticipantCue(_ cue: WorkspaceCallSounds.Cue, in room: Room) {
        guard room.connectionState == .connected else { return }
        Task { @MainActor [weak self] in
            guard let self, self.room === room, connectedAt != nil, room.connectionState == .connected else { return }
            sounds.play(cue)
        }
    }
}
