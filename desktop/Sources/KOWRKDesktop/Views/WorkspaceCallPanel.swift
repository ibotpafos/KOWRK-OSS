import AppKit
import CoreImage.CIFilterBuiltins
import LiveKit
import SwiftUI

struct WorkspaceCallPanel: View {
    let store: WorkspaceStore
    let chat: Conversation?
    private var call: WorkspaceCall { store.call }

    var body: some View {
        Group {
            if let room = call.room {
                ConnectedCallPanel(room: room, store: store, chat: chat)
                    .background(WorkspaceTheme.background)
                    .environment(\.colorScheme, .dark)
            } else {
                VStack(spacing: 12) {
                    WorkspaceAvatar(name: chat?.title ?? "Коврик", size: 72)
                    Text(chat?.title ?? "Звонок")
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                    Text(store.waitingForAnswer ? "Вызов…" : "Подключение…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    WorkspaceActionBar {
                        Button("К чатам", systemImage: "chevron.left") { call.showsStage = false }
                        Button("Отменить звонок", systemImage: "phone.down.fill", action: call.leave)
                            .foregroundStyle(.red)
                            .keyboardShortcut(.cancelAction)
                    }
                    .buttonStyle(WorkspaceActionButtonStyle())
                }
                .padding(WorkspaceTheme.inset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WorkspaceTheme.background)
    }
}

private struct TransferQRCode: View {
    let url: URL
    @State private var image: CGImage?
    @State private var failed = false
    private static let context = CIContext()

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .padding(12)
                    .background(.white)
                    .accessibilityLabel("QR-код переноса")
            } else if failed {
                Text("QR-код недоступен").foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .task {
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(url.absoluteString.utf8)
            if let output = filter.outputImage?.transformed(by: .init(scaleX: 4, y: 4)) {
                image = Self.context.createCGImage(output, from: output.extent)
            }
            failed = image == nil
        }
    }
}

private struct ConnectedCallPanel: View {
    @ObservedObject var room: Room
    let store: WorkspaceStore
    let chat: Conversation?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsChat = false
    @State private var showsAudio = false
    @State private var showsScreenShareOptions = false
    @State private var confirmsRecording = false
    @State private var confirmsPausing = false
    @State private var showsPhoneTransfer = false
    @State private var renderingScreen = false
    private var call: WorkspaceCall { store.call }
    private var title: String { chat?.title ?? "Звонок" }

    private struct RemoteVideo: Identifiable {
        let publication: TrackPublication
        let identity: Participant.Identity?
        let participant: String
        var id: String { publication.sid.stringValue }
        var isScreen: Bool { publication.source == .screenShareVideo }
        var label: String {
            isScreen ? "Экран участника \(participant)" : "Камера участника \(participant)"
        }
    }

    private var remoteVideo: [RemoteVideo] {
        room.remoteParticipants.values.flatMap { participant in
            let name = participant.name.flatMap { $0.isEmpty ? nil : $0 } ?? "Собеседник"
            return participant.videoTracks
                .filter { !$0.isMuted && $0.track is VideoTrack && ($0.source == .camera || $0.source == .screenShareVideo) }
                .map { RemoteVideo(publication: $0, identity: participant.identity, participant: name) }
        }
        .sorted { $0.id < $1.id }
    }

    var body: some View {
        let videos = remoteVideo
        let cameras = videos.filter { !$0.isScreen }
        let layout = CallVideoLayout(
            cameras: cameras.map(\.id), screens: videos.filter(\.isScreen).map(\.id), pin: call.pinnedVideo?.track.stringValue
        )
        let featured = videos.first { $0.id == layout.featured }
        let videosByID = Dictionary(uniqueKeysWithValues: videos.map { ($0.id, $0) })
        let previews = layout.previews.compactMap { videosByID[$0] }
        ZStack {
            videoStage(featured: featured, cameras: cameras)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea(.container, edges: .top)

            VStack(spacing: 8) {
                callHeader
                videoPreviews(previews, pinned: call.pinnedVideo != nil)
                Spacer(minLength: 0)
                callControls
            }
            .padding(12)
        }
        .overlay {
            if showsChat, let chat {
                GeometryReader { bounds in
                    ConversationView(chat: chat, store: store, hidePanel: toggleChat)
                        .frame(width: min(370, bounds.size.width * 0.44),
                               height: min(420, max(1, bounds.size.height - 194)))
                        .clipShape(.rect(cornerRadius: 18))
                        .overlay {
                            RoundedRectangle(cornerRadius: 18)
                                .strokeBorder(WorkspaceTheme.hairline)
                                .allowsHitTesting(false)
                        }
                        .shadow(color: .black.opacity(0.35), radius: 14, y: 5)
                        .padding(.trailing, 12)
                        .padding(.bottom, 72)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }
                .transition(.opacity.combined(with: .offset(y: 8)))
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: showsChat)
        .alert("Записать звук звонка?", isPresented: $confirmsRecording) {
            Button("Записать", action: call.startRecording)
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Начинайте запись только если все участники согласны. Звук останется на этом Mac.")
        }
        .alert("Поставить запись на паузу?", isPresented: $confirmsPausing) {
            Button("Продолжить запись", role: .cancel) {}
            Button("Пауза записи", role: .destructive, action: call.notes.pause)
        } message: {
            Text("Звонок не прервётся, но разговор на паузе не попадёт в расшифровку.")
        }
        .onExitCommand {
            if showsAudio { showsAudio = false }
            else if showsChat { toggleChat() }
        }
    }

    private var callHeader: some View {
        HStack(alignment: .top, spacing: 9) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).lineLimit(1)
                HStack(spacing: 10) {
                    if room.connectionState == .connected {
                        Text("В звонке: \(room.remoteParticipants.count + 1)")
                            .accessibilityIdentifier("call-participants")
                    }
                    WorkspaceCallStatus(room: room, call: call)
                }
                if call.encrypted {
                    Label(call.verifiedRemoteMedia ? "Поток собеседника расшифрован" : "Сквозное шифрование",
                          systemImage: "lock.shield")
                        .accessibilityIdentifier("encrypted-media-status")
                    if let warning = call.encryptionWarning {
                        Text(warning).foregroundStyle(.orange)
                    }
                }
                if room.connectionState == .connected {
                    if call.sharing {
                        Label(call.sharingAudio ? "Вы показываете экран со звуком" : "Вы показываете экран",
                              systemImage: "macwindow")
                            .foregroundStyle(.secondary)
                    }
                    if let name = room.activeSpeakers.first(where: { $0 is RemoteParticipant })?.name {
                        Text("Говорит \(name)").foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            .font(.caption)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .workspaceGlass(in: .rect(cornerRadius: 18))
            Spacer(minLength: 0)
            WorkspaceActionBar {
                Button("К чатам", systemImage: "chevron.left") { call.showsStage = false }
                Button(showsChat ? "Свернуть чат" : "Открыть чат",
                       systemImage: showsChat ? "bubble.left.fill" : "bubble.left", action: toggleChat)
                    .disabled(chat == nil)
            }
            .buttonStyle(WorkspaceActionButtonStyle())
            .layoutPriority(1)
        }
    }

    private func toggleChat() {
        guard let chat else { return }
        if !showsChat { store.select(chat.id) }
        showsChat.toggle()
    }

    private var callControls: some View {
        WorkspaceActionBar {
            Group {
                control(call.microphone ? "Выключить микрофон" : "Включить микрофон",
                        call.microphone ? "mic.fill" : "mic.slash",
                        tint: call.microphone ? .primary : .secondary, call.toggleMicrophone)
                control(call.camera ? "Выключить камеру" : "Включить камеру",
                        call.camera ? "video.fill" : "video.slash",
                        tint: call.camera ? .primary : .secondary, call.toggleCamera)
            }
            .disabled(room.connectionState != .connected || !call.mediaReady)
            control(call.sharing ? "Остановить показ" : "Показать экран", "macwindow",
                    tint: call.sharing ? WorkspaceTheme.accent : .primary) {
                if call.sharing { call.stopSharing() } else { showsScreenShareOptions = true }
            }
            .popover(isPresented: $showsScreenShareOptions, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    Button("Показать без звука") {
                        showsScreenShareOptions = false
                        call.shareScreen(includesAudio: false)
                    }
                    .workspaceGlassButton()
                    Button("Показать со звуком") {
                        showsScreenShareOptions = false
                        call.shareScreen(includesAudio: true)
                    }
                    .workspaceGlassButton()
                    .disabled(!call.microphone)
                    Text(call.microphone ? "При показе окна слышно всё приложение."
                         : "Для показа со звуком включите микрофон.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Отмена") { showsScreenShareOptions = false }
                        .workspaceGlassButton()
                        .keyboardShortcut(.cancelAction)
                }
                .padding(14)
            }
            .disabled(!call.mediaReady || (!call.sharing && room.connectionState != .connected))
            control(call.notes.recording ? "Пауза записи" : (call.notes.isPaused ? "Продолжить запись" : "Записать звук звонка"),
                    call.notes.recording ? "pause.circle.fill" : "record.circle",
                    tint: call.notes.recording ? .red : .primary) {
                if call.notes.recording { confirmsPausing = true }
                else if call.notes.isPaused { call.startRecording() }
                else { confirmsRecording = true }
            }
            .disabled(call.encrypted || !call.notes.recording && (room.connectionState != .connected || call.connectedAt == nil))
            .help(call.encrypted ? "Защищённый звонок не записывается" : "Запись звука звонка")
            .accessibilityIdentifier("call-recording-toggle")
            control(showsAudio ? "Скрыть настройки звука" : "Настройки звука", "speaker.wave.2",
                    tint: showsAudio ? WorkspaceTheme.accent : .primary) {
                showsAudio.toggle()
            }
            .popover(isPresented: $showsAudio, arrowEdge: .top) { audioCard }
            control("Перенести на iPhone", "iphone") {
                showsPhoneTransfer = true
                store.transferCallToPhone()
            }
            .disabled(room.connectionState != .connected || call.returningToMac)
            .popover(isPresented: $showsPhoneTransfer, arrowEdge: .top) { phoneTransferCard }
            control("Выйти из звонка", "phone.down.fill", tint: .red, call.leave)
        }
    }

    private var phoneTransferCard: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            VStack(spacing: 12) {
                Text("Перенести звонок на iPhone").font(.headline)
                if let transfer = call.phoneTransfer, !transfer.isExpired {
                    if let airDrop = NSSharingService(named: .sendViaAirDrop),
                       airDrop.canPerform(withItems: [transfer.url]) {
                        Button("Отправить через AirDrop", systemImage: "airdrop") {
                            airDrop.perform(withItems: [transfer.url])
                        }
                        .workspaceGlassButton()
                        .accessibilityIdentifier("call-transfer-airdrop")
                        Text("Выберите iPhone, откройте ссылку в Safari и нажмите «Продолжить звонок».")
                            .foregroundStyle(.secondary)
                    }
                    TransferQRCode(url: transfer.url).id(transfer.url)
                    Text("Можно также выбрать Handoff на iPhone или отсканировать QR. Mac отключится после подключения микрофона iPhone.")
                        .foregroundStyle(.secondary)
                    if call.encrypted {
                        Text("На iPhone введите тот же общий код K1-… Он не входит в ссылку или QR. Переносится только звук.")
                            .foregroundStyle(.secondary)
                    }
                    Button("Скопировать ссылку переноса") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(transfer.url.absoluteString, forType: .string)
                    }
                    .workspaceGlassButton()
                } else if call.phoneTransferRequest != nil {
                    ProgressView("Создаём QR-код…")
                } else {
                    Text(call.phoneTransferError ?? "QR-код истёк")
                    Button("Новый QR-код", action: store.transferCallToPhone)
                        .workspaceGlassButton()
                }
            }
            .multilineTextAlignment(.center)
            .padding(16)
            .frame(width: 288)
        }
    }

    private var audioCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Звук").font(.headline)
                Spacer()
                Button("Закрыть", systemImage: "xmark") { showsAudio = false }
                    .labelStyle(.iconOnly)
                    .workspaceGlassButton()
                    .keyboardShortcut(.cancelAction)
                    .help("Закрыть настройки звука")
            }
            CallAudioControls(call: call)
        }
        .padding(14)
        .frame(width: 300)
    }

    private var localCameras: [TrackPublication] {
        room.localParticipant.videoTracks.filter { $0.source == .camera && !$0.isMuted && $0.track is VideoTrack }
    }

    @ViewBuilder private func videoPreviews(_ previews: [RemoteVideo], pinned: Bool) -> some View {
        let local = localCameras
        if pinned || !previews.isEmpty || !local.isEmpty {
            HStack(spacing: 8) {
                if pinned {
                    Button("Авто", systemImage: "rectangle.on.rectangle") { call.pinnedVideo = nil }
                        .buttonStyle(WorkspaceActionButtonStyle())
                        .background(.black.opacity(0.65), in: .rect(cornerRadius: 10))
                        .accessibilityLabel("Автоматический вид")
                }
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(previews) { video in
                            videoButton(video).frame(width: 120)
                        }
                        ForEach(local, id: \.sid) { camera in
                            cameraTile(camera).frame(width: 120)
                                .accessibilityLabel("Ваша камера")
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .defaultScrollAnchor(.trailing, for: .alignment)
            }
            .frame(height: 68)
        }
    }

    @ViewBuilder private func videoStage(featured: RemoteVideo?, cameras: [RemoteVideo]) -> some View {
        if let featured, featured.isScreen, let track = featured.publication.track as? VideoTrack {
            SwiftUIVideoView(track, layoutMode: .fill, mirrorMode: .off, isRendering: $renderingScreen)
                .id(featured.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black)
                .clipped()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Демонстрация экрана")
                .accessibilityValue(renderingScreen ? "Видео отображается" : "Ожидание видео")
                .accessibilityIdentifier("call-featured-screen")
        } else if let featured {
            cameraTile(featured.publication, layoutMode: .fill)
                .id(featured.id)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(featured.label) в центре")
                .accessibilityIdentifier("call-featured-camera")
        } else if !cameras.isEmpty {
            GeometryReader { proxy in
                let columns = cameras.count <= 1 ? 1 : (cameras.count <= 4 ? 2 : 3)
                let rows = (cameras.count + columns - 1) / columns
                let rowHeight = max(1, (proxy.size.height - CGFloat(rows - 1) * 8) / CGFloat(rows))
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 8) {
                    ForEach(cameras) { camera in
                        videoButton(camera, layoutMode: .fill).frame(height: rowHeight)
                    }
                }
            }
            .padding(.horizontal, 12)
        } else {
            VStack(spacing: 14) {
                WorkspaceAvatar(name: title, size: 76)
                Text(title).font(.title2.weight(.semibold)).lineLimit(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func videoButton(_ video: RemoteVideo, layoutMode: VideoView.LayoutMode = .fit) -> some View {
        Button {
            guard let identity = video.identity else { return }
            call.pinnedVideo = WorkspaceCall.VideoPin(participant: identity, source: video.publication.source, track: video.publication.sid)
        } label: {
            cameraTile(video.publication, layoutMode: layoutMode)
                .overlay(alignment: .bottomLeading) {
                    Label(video.participant, systemImage: video.isScreen ? "rectangle.on.rectangle" : "video")
                        .font(.caption2)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.7), in: .rect(cornerRadius: 5))
                        .padding(4)
                        .allowsHitTesting(false)
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Закрепить: \(video.label)")
        .help(video.label)
    }

    @ViewBuilder private func cameraTile(_ camera: TrackPublication, layoutMode: VideoView.LayoutMode = .fit) -> some View {
        if let track = camera.track as? VideoTrack {
            SwiftUIVideoView(track, layoutMode: layoutMode)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black)
                .clipShape(.rect(cornerRadius: WorkspaceTheme.radius))
                .overlay {
                    RoundedRectangle(cornerRadius: WorkspaceTheme.radius)
                        .strokeBorder(WorkspaceTheme.hairline)
                        .allowsHitTesting(false)
                }
        }
    }

    private func control(
        _ title: String, _ icon: String, tint: Color = .primary, _ action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .foregroundStyle(tint)
        }
        .buttonStyle(WorkspaceActionButtonStyle(iconOnly: true))
        .accessibilityLabel(title)
        .help(title)
    }
}

struct WorkspaceCallStatus: View {
    @ObservedObject var room: Room
    let call: WorkspaceCall

    private var network: (label: String, color: Color) {
        if call.reconnecting { return ("Переподключение…", .orange) }
        switch room.connectionState {
        case .connecting: return ("Подключение…", .secondary)
        case .reconnecting: return ("Переподключение…", .orange)
        case .disconnecting, .disconnected:
            return call.connectedAt == nil ? ("Подключение…", .secondary) : ("Связь потеряна", .red)
        case .connected:
            switch room.localParticipant.connectionQuality {
            case .excellent: return ("Сеть отличная", WorkspaceTheme.online)
            case .good: return ("Сеть хорошая", WorkspaceTheme.online)
            case .poor: return ("Сеть слабая", .orange)
            case .lost: return ("Связь нестабильна", .orange)
            case .unknown: return ("Оценка сети…", .secondary)
            @unknown default: return ("Оценка сети…", .secondary)
            }
        @unknown default: return ("Оценка сети…", .secondary)
        }
    }

    var body: some View {
        let network = network
        HStack(spacing: 10) {
            if let connectedAt = call.connectedAt {
                Text(connectedAt, style: .timer)
                    .monospacedDigit()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Длительность звонка")
                    .accessibilityValue(Text(connectedAt, style: .timer))
                    .accessibilityIdentifier("call-duration")
            }
            Label(network.label, systemImage: "waveform.path")
                .foregroundStyle(network.color)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(network.label)
                .accessibilityIdentifier("call-network")
        }
        .font(.caption)
    }
}
