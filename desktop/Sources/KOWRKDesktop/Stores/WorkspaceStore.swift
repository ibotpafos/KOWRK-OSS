import Foundation
import Observation
import AppKit

@MainActor @Observable
final class WorkspaceStore {
    struct History {
        var messages: [Message] = []
        var loaded = false
        var requestID: String?
        var loading: Bool { requestID != nil }
        var more = false
        var catchup: Int64?
        var before: Int64?
        var focusSequence: Int64?
        var error: String?
        var latestArrival: String?
    }

    private var bridge: RustBridge?
    private var histories: [String: History] = [:]
    private var chatPreferences = ChatPreferences()
    private var chatPreferencesKey: String?
    private(set) var signingOut = false
    private var submitting: Set<String> = []
    private var sendFailure: (conversation: String, message: String?)?
    private(set) var checklistSubmission: ChatChecklist.Submission?
    private(set) var updatingChecklists: Set<ChatChecklist.Key> = []
    private var sentReads: [String: Int64] = [:]
    private(set) var peerReads: [String: Int64] = [:]
    private var presenceUpdates: [String: Presence] = [:]
    private var directoryPresenceReady = false
    private let notifications = WorkspaceNotifications()
    private let sentSound = NSSound(named: "Pop")
    private let receivedSound = NSSound(named: "Tink")
    private var chatSoundsEnabled: Bool {
        UserDefaults.standard.object(forKey: ChatNotification.soundsKey) as? Bool ?? true
    }
    private(set) var pending: [PendingMessage] = []
    private(set) var attachments: [String: [AttachmentDraft]] = [:]
    let playback = VoicePlayback()
    let call = WorkspaceCall()
    var incomingCall: String? { incomingAlert.conversationID }
    var incomingCallName: String {
        incomingCallerName ?? conversations.first { $0.id == incomingCall }?.title ?? "Коврик"
    }
    private var incomingCallerName: String?
    private var incomingRingID: String?
    private(set) var incomingEncrypted = false
    var protectedCallPrompt: ProtectedCallPrompt?
    private struct Ring {
        let id: String
        let conversation: String
        var encrypted = false
    }
    private var managedCall: Ring?
    private var pendingRing: Ring?
    private var ringDeadline: Task<Void, Never>?
    private(set) var waitingForAnswer = false {
        didSet {
            if waitingForAnswer != oldValue {
                call.sounds.setRinging(waitingForAnswer ? .outgoing : nil)
            }
        }
    }
    var presentIncomingCall: (() -> Void)?
    var hideIncomingCall: (() -> Void)?
    private var incomingAlert = IncomingCallAlert() {
        didSet {
            if oldValue.conversationID != nil, oldValue.conversationID != incomingCall {
                call.sounds.setRinging(nil)
                hideIncomingCall?()
            }
        }
    }
    private(set) var waitingCallLink: String?
    private var waitingPhoneReturn: UUID?
    private var phoneReturnRequest: String?
    private(set) var loadingVoice: String?
    private var voiceRequest: String?
    private let transcriber = VoiceTranscriber()
    private(set) var transcribingVoice: String?
    // shortcut: transcripts stay in memory until sign-out; add local persistence if needed after relaunch.
    private(set) var transcripts: [String: String] = [:]
    private(set) var transcriptErrors: [String: String] = [:]
    private var downloads: [String: Download] = [:]
    private static let thumbnailQueue = DispatchQueue(label: "kowrk.chat.thumbnails", qos: .userInitiated)
    // shortcut: small thumbnails are cached until logout; originals live only while previewing.
    private(set) var images: [String: NSImage] = [:]
    private(set) var failedImages: Set<String> = []
    var filePreview: Message.Attachment?
    private(set) var previewError: String?
    private var shownNotifications: [String: Int64] = [:]
    private var previewFiles: [String: URL] = [:]
    private(set) var conversations: [Conversation] = []
    private(set) var people: [Person] = []
    private(set) var user: Person?
    private(set) var selected: String?
    private(set) var initialized = false
    private(set) var loginBusy = false
    private var loginRequestID: String?
    private var signInSheet: WorkspaceSignIn?
    private(set) var connected = false
    var notice: String?
    var revealChat: ((String) -> Void)?
    var showsSettings = false
    enum Profile { case account, contact }
    var profile: Profile?
    var showsProfile: Bool { profile == .account || (profile == .contact && activeChat?.peer_id != nil) }
    var canPlaceCall: Bool { connected && call.conversationID == nil && incomingCall == nil }
    private(set) var results: [Message] = []
    private var searchQuery = ""
    private var jump: [String: Int64] = [:]
    private(set) var reply: [String: Message] = [:]
    private(set) var members: [Member] = []
    private(set) var membersAllowed = false
    private(set) var membersError: String?
    private(set) var membersBusy = false
    private(set) var diagnosticsBusy = false
    private(set) var diagnosticsMessage: String?
    private(set) var diagnosticReports: [DiagnosticInboxItem]?

    func submitDiagnostic(_ report: DiagnosticReport) {
        requestDiagnostics(Command(type: "diagnostics_submit", report: report))
    }

    func loadDiagnostics() {
        guard membersAllowed else { return }
        requestDiagnostics(Command(type: "diagnostics_list"))
    }

    private func requestDiagnostics(_ command: Command) {
        guard !diagnosticsBusy else { return }
        diagnosticsBusy = request(command)
        diagnosticsMessage = diagnosticsBusy ? nil : "Отчёт недоступен. Проверьте подключение и вход."
    }

    func readCursor(_ id: String) -> Int64 { sentReads[id] ?? 0 }

    func loadMembers() {
        guard user != nil, !membersBusy else { return }
        membersError = nil
        membersBusy = request(Command(type: "members"))
    }

    func invite(_ email: String) {
        let mail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mail.isEmpty else { return }
        request(Command(type: "member", verb: "invite", email: mail))
    }

    func revoke(_ email: String) {
        request(Command(type: "member", verb: "revoke", email: email))
    }

    func startReply(_ message: Message) { reply[message.conversation_id] = message }

    func cancelReply() {
        if let selected { reply[selected] = nil }
    }

    init() {
        notifications.onOpen = { [weak self] id in self?.openChat(id) }
        call.onLeave = { [weak self] transferred in self?.endManagedCall(transferred: transferred) }
        call.onPhoneTransferNeeded = { [weak self] in self?.transferCallToPhone() }
        call.onPeerLeft = { [weak self] in
            guard let self, self.managedCall != nil else { return }
            self.call.leave()
        }
    }

    private struct Download {
        let url: URL
        let voice: String?
        let preview: Message.Attachment?
        let transcription: (id: String, language: TranscriptLanguage)?
    }

    var activeChat: Conversation? { conversations.first { $0.id == selected } }
    func history(in id: String) -> History { histories[id] ?? History() }

    var orderedConversations: [Conversation] { chatPreferences.ordered(conversations) }

    func draft(in id: String) -> String { chatPreferences.drafts[id] ?? "" }

    func setDraft(_ value: String, in id: String) {
        guard chatPreferencesKey != nil, value != draft(in: id) else { return }
        chatPreferences.drafts[id] = value.isEmpty ? nil : value
        saveChatPreferences()
    }

    func canSend(in id: String) -> Bool {
        !submitting.contains(id) && !draft(in: id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func isPinned(_ id: String) -> Bool { chatPreferences.pinned.contains(id) }
    func isMuted(_ id: String) -> Bool { chatPreferences.muted.contains(id) }

    func togglePin(_ id: String) {
        if chatPreferences.pinned.remove(id) == nil { chatPreferences.pinned.insert(id) }
        saveChatPreferences()
    }

    func toggleMute(_ id: String) {
        if chatPreferences.muted.remove(id) == nil {
            chatPreferences.muted.insert(id)
            for notice in ChatNotification.ids(in: shownNotifications, chat: id) {
                notifications.remove(id: notice)
                shownNotifications[notice] = nil
            }
        }
        saveChatPreferences()
    }

    private func saveChatPreferences() {
        if let chatPreferencesKey { chatPreferences.save(chatPreferencesKey) }
    }

    @ObservationIgnored private var listener: Task<Void, Never>?

    deinit { listener?.cancel() }

    func startListening() {
        guard self.bridge == nil else { return }
        let bridge = RustBridge()
        guard bridge.available else {
            initialized = true
            notice = "Не удалось запустить ядро Коврика"
            return
        }
        self.bridge = bridge
        listener = Task { [weak self, events = bridge.events] in
            let decoder = JSONDecoder()
            for await data in events {
                guard let self else { return }
                do { self.consume(try decoder.decode(CoreEvent.self, from: data)) }
                catch { self.notice = "Не удалось прочитать ответ ядра" }
            }
        }
    }

    func lastMessage(_ id: String) -> Message? { histories[id]?.messages.last }

    func presence(for chat: Conversation) -> Presence? {
        guard connected, let id = chat.peer_id else { return nil }
        if let latest = presenceUpdates[id] { return latest }
        guard directoryPresenceReady, let person = people.first(where: { $0.id == id }),
              let online = person.online
        else { return nil }
        return Presence(online: online, lastSeen: person.last_seen)
    }

    func login() {
        guard !loginBusy else { return }
        let id = UUID().uuidString
        if request(Command(type: "login", request_id: id)) {
            loginBusy = true
            loginRequestID = id
            notice = nil
        }
    }

    func cancelLogin() {
        request(Command(type: "cancel_login"))
        clearLoginPresentation()
    }

    private func clearLoginPresentation() {
        loginBusy = false
        loginRequestID = nil
        signInSheet?.stop()
        signInSheet = nil
    }

    private func showLogin(_ event: CoreEvent) {
        guard let id = loginRequestID, id == event.request_id else { return }
        guard let url = event.login_url, let window = NSApp.keyWindow ?? NSApp.mainWindow else {
            cancelLogin()
            notice = "Откройте окно Коврика и повторите вход."
            return
        }
        let sheet = WorkspaceSignIn(window: window)
        signInSheet = sheet
        if !sheet.start(url, onFailure: { [weak self] canceled in
            guard let self, self.loginRequestID == id else { return }
            self.cancelLogin()
            if !canceled { self.notice = "Не удалось открыть окно входа. Попробуйте ещё раз." }
        }) {
            cancelLogin()
            notice = "Не удалось открыть окно входа. Попробуйте ещё раз."
        }
    }


    func signOut() {
        guard !signingOut else { return }
        if request(Command(type: "sign_out")) {
            signingOut = true
            notice = nil
        }
    }
    func refresh() { request(Command(type: "lists")) }
    func direct(_ person: Person) { request(Command(type: "direct", user_id: person.id)) }

    var callBlocksUpdate: Bool {
        call.conversationID != nil || incomingCall != nil || phoneReturnRequest != nil || protectedCallPrompt?.returnTicket != nil
    }

    func continuePhoneCall(_ id: UUID) {
        guard user != nil else {
            waitingPhoneReturn = id
            notice = "Войдите в тот же аккаунт Коврика, чтобы продолжить звонок"
            return
        }
        waitingPhoneReturn = nil
        guard call.conversationID == nil else {
            notice = "Сначала выйдите из текущего звонка на Mac"
            return
        }
        guard phoneReturnRequest == nil, protectedCallPrompt == nil else { return }
        let requestID = UUID().uuidString
        if request(Command(type: "call_return", request_id: requestID, handoff_code: id.uuidString)) {
            phoneReturnRequest = requestID
        }
    }

    func transferCallToPhone() {
        guard let id = call.conversationID, let room = call.room?.name,
              let requestID = call.beginPhoneTransfer() else { return }
        if !request(Command(type: "call_handoff", conversation_id: id, request_id: requestID, room: room, encrypted: call.encrypted)) {
            call.phoneTransferFailed()
        }
    }

    func joinCall(_ id: String, start: Bool, muted: Bool = false, video: Bool = false) {
        guard let attempt = call.begin(id, muted: muted, video: video) else { return }
        if !request(Command(type: "call", conversation_id: id, request_id: attempt, start: start)) {
            call.leave()
            return
        }
        if incomingCall == id { dismissIncomingCall() }
        if conversations.contains(where: { $0.id == id }) { select(id) }
    }

    func promptProtectedCall(_ conversation: String) {
        guard connected, conversation != "team", incomingCall == nil, call.conversationID == nil else { return }
        protectedCallPrompt = .init(conversation: conversation)
    }

    func confirmProtectedCall(_ prompt: ProtectedCallPrompt, key: CallEncryptionKey) {
        guard protectedCallPrompt?.id == prompt.id else { return }
        protectedCallPrompt = nil
        if let ticket = prompt.returnTicket {
            guard user != nil, let callID = ticket.call_id, let uuid = UUID(uuidString: callID),
                  let request = ticket.request_id, let iphone = ticket.handoff_identity,
                  call.begin(prompt.conversation, muted: false, requestID: request,
                             mediaKey: key.mediaKey(callID: uuid)) != nil else { return }
            let ring = Ring(id: callID, conversation: prompt.conversation, encrypted: true)
            call.waitForPhoneReturn(iphone) { [weak self] in self?.managedCall = ring }
            call.receiveTicket(ticket)
            if conversations.contains(where: { $0.id == prompt.conversation }) { select(prompt.conversation) }
        } else if let incomingID = prompt.incomingID {
            guard incomingRingID == incomingID, incomingCall == prompt.conversation, incomingEncrypted else { return }
            answerIncomingCall(video: prompt.video, encryption: key)
        } else {
            placeCall(prompt.conversation, encryption: key)
        }
    }

    func placeCall(_ conversation: String, video: Bool = false, encryption: CallEncryptionKey? = nil) {
        let id = UUID()
        guard connected, pendingRing == nil, incomingCall == nil, conversation != "team",
              call.begin(conversation, muted: false, video: video, mediaKey: encryption?.mediaKey(callID: id)) != nil else { return }
        let ring = Ring(id: id.uuidString.lowercased(), conversation: conversation, encrypted: encryption != nil)
        managedCall = ring
        pendingRing = ring
        waitingForAnswer = true
        if !sendCallAction("ring", for: ring, requestID: "ring-\(ring.id)") {
            pendingRing = nil
            managedCall = nil
            call.leave()
            return
        }
        ringDeadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(42))
            guard !Task.isCancelled, let self, self.waitingForAnswer else { return }
            self.call.leave()
            self.call.error = "Собеседник не ответил"
        }
    }

    func answerIncomingCall(video: Bool, encryption: CallEncryptionKey? = nil) {
        guard let conversation = incomingCall else { return }
        guard let id = incomingRingID else {
            guard encryption == nil else { return }
            joinCall(conversation, start: false, video: video)
            return
        }
        if incomingEncrypted && encryption == nil {
            protectedCallPrompt = .init(conversation: conversation, incomingID: id, video: video)
            return
        }
        guard incomingEncrypted == (encryption != nil), let callUUID = UUID(uuidString: id),
              let attempt = call.begin(conversation, muted: false, video: video,
                                       mediaKey: encryption?.mediaKey(callID: callUUID)) else { return }
        let ring = Ring(id: id, conversation: conversation, encrypted: incomingEncrypted)
        managedCall = ring
        dismissIncomingCall()
        select(conversation)
        if !sendCallAction("accept", for: ring, requestID: attempt) { call.leave() }
    }

    func declineIncomingCall() {
        if let id = incomingRingID, let conversation = incomingCall {
            sendCallAction("decline", for: Ring(id: id, conversation: conversation))
        }
        dismissIncomingCall()
    }

    @discardableResult
    private func sendCallAction(_ action: String, for ring: Ring, requestID: String = UUID().uuidString) -> Bool {
        let mode = ring.encrypted && (action == "ring" || action == "accept" || action == "ticket")
        return request(Command(type: "direct_call", conversation_id: ring.conversation, request_id: requestID,
                               call_id: ring.id, action: mode ? "\(action)_encrypted" : action))
    }

    private func endManagedCall(transferred: Bool) {
        ringDeadline?.cancel()
        ringDeadline = nil
        waitingForAnswer = false
        let ring = managedCall
        managedCall = nil
        if !transferred, let ring, pendingRing?.id != ring.id { confirmCallEnd(ring) }
    }

    private func confirmCallEnd(_ ring: Ring) {
        sendCallAction("end", for: ring, requestID: "end-\(ring.id)")
    }

    private func callResponse(_ event: CoreEvent) {
        if event.request_id?.hasPrefix("end-") == true {
            if event.message != nil { notice = "Не удалось подтвердить завершение звонка на сервере" }
            return
        }
        if let ring = pendingRing, event.request_id == "ring-\(ring.id)" {
            pendingRing = nil
            if managedCall?.id != ring.id {
                if event.message == nil { confirmCallEnd(ring) }
                return
            }
            if let error = event.message {
                managedCall = nil
                call.leave()
                call.error = error
            }
        } else if event.request_id == call.attempt, let error = event.message {
            call.leave()
            call.error = error
        }
    }

    private func handleDirectCall(_ event: CoreEvent.Wire) {
        guard let id = event.call_id, let conversation = event.conversation_id else { return }
        switch event.status {
        case "ringing":
            guard event.caller_id != user?.id, connected, incomingCall == nil, call.conversationID == nil,
                  incomingAlert.receive(conversation, active: true, incoming: true, currentCall: nil) else { return }
            incomingRingID = id
            incomingEncrypted = event.encrypted == true
            incomingCallerName = event.caller_name
            showIncomingCall()
            if !conversations.contains(where: { $0.id == conversation }) { refresh() }
        case "accepted":
            if incomingRingID == id { dismissIncomingCall() }
            guard let ring = managedCall, ring.id == id, waitingForAnswer, let attempt = call.attempt else { return }
            ringDeadline?.cancel()
            waitingForAnswer = false
            if !sendCallAction("ticket", for: ring, requestID: attempt) { call.leave() }
        case "ended", "declined", "missed":
            if incomingRingID == id { dismissIncomingCall() }
            if event.status == "ended", let index = conversations.firstIndex(where: { $0.id == conversation }) {
                conversations[index].call_active = false
            }
            guard managedCall?.id == id else { return }
            managedCall = nil
            call.leave()
            if event.status == "declined" { call.error = "Собеседник отклонил звонок" }
            if event.status == "missed" { call.error = "Собеседник не ответил" }
        default: break
        }
    }

    private func showIncomingCall() {
        presentIncomingCall?()
        call.sounds.setRinging(.incoming)
    }

    func openCallLink(_ id: String) {
        guard id != "team" else { return }
        guard user != nil else {
            waitingCallLink = id
            return
        }
        waitingCallLink = nil
        if call.conversationID == id {
            call.showsStage = true
            return
        } else if call.conversationID != nil {
            notice = "Завершите текущий звонок, чтобы подключиться по ссылке"
        } else {
            joinCall(id, start: false, muted: true)
        }
    }

    func sendCallLink(_ id: String) {
        guard let link = CallLink.deepLink(for: id) else { return }
        sendText(link.absoluteString, to: id)
    }

    func copyCallLink(_ id: String) {
        guard let link = CallLink.url(for: id) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link.absoluteString, forType: .string)
    }

    func dismissIncomingCall() {
        incomingAlert.clear()
        incomingCallerName = nil
        incomingRingID = nil
        incomingEncrypted = false
        if protectedCallPrompt?.incomingID != nil { protectedCallPrompt = nil }
    }

    func select(_ id: String?) {
        guard id != "team" else { return }
        profile = nil
        selected = id
        guard let id else { return }
        clearUnread(id)
        let value = histories[id] ?? History()
        if !value.loaded || value.catchup != nil { load(id, after: value.catchup) }
    }

    @discardableResult
    func loadOlder(in id: String) -> Bool {
        let history = history(in: id)
        guard connected, history.more, let first = history.messages.first else { return false }
        return load(id, before: first.seq)
    }

    func retryHistory(in id: String) {
        let history = history(in: id)
        if let before = history.before {
            load(id, before: before)
        } else {
            load(id, after: history.catchup)
        }
    }

    func takeSearchAnchor(in id: String) -> Int64? {
        let target = histories[id]?.focusSequence
        histories[id]?.focusSequence = nil
        return target
    }

    func markRead(_ id: String, through seq: Int64) {
        guard connected, !showsSettings, (!showsProfile || call.showsStage), selected == id, seq > sentReads[id, default: 0],
              bridge?.send(Command(type: "read", conversation_id: id, seq: seq)) == true else { return }
        sentReads[id] = seq
        clearUnread(id)
        for notice in ChatNotification.ids(in: shownNotifications, chat: id, through: seq) {
            notifications.remove(id: notice)
            shownNotifications.removeValue(forKey: notice)
        }
    }

    private func clearUnread(_ id: String) {
        guard let index = conversations.firstIndex(where: { $0.id == id }), conversations[index].unreadCount > 0 else { return }
        conversations[index].unread = 0
        updateBadge()
    }

    private func isViewing(_ id: String) -> Bool {
        NSApp.isActive && NSApp.keyWindow?.identifier?.rawValue == "workspace"
            && selected == id && !call.showsStage && !showsSettings && !showsProfile
    }

    private func playMessageSound(_ sound: NSSound?) {
        sound?.stop()
        sound?.volume = 0.45
        sound?.play()
    }

    private func bump(_ id: String, at time: Int64) {
        guard let index = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[index].updated_at = time
        guard index > 0 else { return }
        let chat = conversations.remove(at: index)
        conversations.insert(chat, at: 0)
    }

    private func updateBadge() {
        let total = conversations.reduce(0) { $0 + $1.unreadCount }
        NSApp.dockTile.badgeLabel = total > 0 ? String(total) : nil
    }

    func openChat(_ id: String) {
        guard id == incomingCall || conversations.contains(where: { $0.id == id }) else { return }
        showsSettings = false
        call.showsStage = false
        if let revealChat { revealChat(id) } else { select(id) }
    }

    func search(_ text: String) {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2, request(Command(type: "search", query: query)) else {
            clearSearch()
            return
        }
        searchQuery = query
        results = []
    }

    func clearSearch() {
        searchQuery = ""
        results = []
    }

    func open(_ message: Message) {
        let id = message.conversation_id
        guard conversations.contains(where: { $0.id == id }) else { return }
        profile = nil
        selected = id
        clearUnread(id)
        if load(id, before: message.seq + 1, replacing: true) {
            jump[id] = message.seq
        }
        clearSearch()
    }

    private func rememberPeerRead(_ seq: Int64, in id: String) {
        if seq > peerReads[id, default: 0] { peerReads[id] = seq }
    }

    func sendDraft(in id: String) {
        guard canSend(in: id) else { return }
        sendText(draft(in: id), to: id)
    }

    private func sendText(_ text: String, to id: String) {
        guard !submitting.contains(id) else { return }
        if request(Command(type: "send", conversation_id: id, text: text)) {
            submitting.insert(id)
        }
    }

    func submitChecklist(_ draft: ChatChecklist.Draft, in id: String, requestID: String) {
        guard connected, draft.valid, checklistSubmission?.sending != true else { return }
        let op = ChatChecklist.Request(op: "create", client_id: requestID, title: draft.title, items: draft.items)
        if request(Command(type: "checklist", conversation_id: id, request_id: requestID, checklist: op)) {
            checklistSubmission = .init(id: requestID, sending: true)
        }
    }

    func refreshChecklist(_ key: ChatChecklist.Key) {
        guard connected else { return }
        request(Command(type: "checklist", conversation_id: key.conversation, request_id: UUID().uuidString,
                        checklist: .init(op: "read", seq: key.seq)))
    }

    func setChecklistItem(_ key: ChatChecklist.Key, item: Int, done: Bool) {
        guard connected, !updatingChecklists.contains(key) else { return }
        let op = ChatChecklist.Request(op: "toggle", seq: key.seq, item: item, done: done)
        if request(Command(type: "checklist", conversation_id: key.conversation, request_id: UUID().uuidString, checklist: op)) {
            updatingChecklists.insert(key)
        }
    }

    private func mergeChecklistUpdate(_ message: Message) {
        let id = message.conversation_id
        guard let revision = message.checklist?.revision,
              let current = histories[id]?.messages.message(withSequence: message.seq),
              revision > (current.checklist?.revision ?? -1) else { return }
        merge([message], into: id)
    }

    func attach(_ files: [ComposerAttachment], to id: String) {
        guard selected == id, user != nil, attachments[id]?.first?.bytes == nil else { return }
        attachments[id, default: []].append(contentsOf: files.map { AttachmentDraft(file: $0) })
    }

    func removeAttachment(_ attachment: AttachmentDraft.ID, in id: String) {
        guard attachments[id]?.first?.bytes == nil else { return }
        attachments[id]?.removeAll { $0.id == attachment }
        if attachments[id]?.isEmpty == true { attachments[id] = nil }
    }

    func sendAttachments(in id: String) {
        guard let draft = attachments[id]?.first, draft.bytes == nil else { return }
        if request(Command(type: "upload", conversation_id: id, path: draft.file.url.path,
                           kind: draft.file.kind, waveform: draft.file.waveform)) {
            attachments[id]?[0].error = nil
            attachments[id]?[0].bytes = 0
        }
    }

    func saveAttachment(_ attachment: Message.Attachment) async {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = attachment.name
        guard await panel.begin() == .OK, let url = panel.url, user != nil else { return }
        download(attachment, to: url)
    }

    func toggleVoice(_ attachment: Message.Attachment) {
        let active = playback.playing == attachment.id || loadingVoice == attachment.id
        playback.stop()
        loadingVoice = nil
        voiceRequest = nil
        guard !active else { return }
        let url = FileManager.default.temporaryDirectory.appending(path: "kowrk-\(UUID()).m4a")
        download(attachment, to: url, voice: attachment.id)
    }

    func transcribeVoice(_ attachment: Message.Attachment, language: TranscriptLanguage = .automatic) {
        guard user != nil, attachment.kind == "voice", transcribingVoice == nil else { return }
        if let ms = attachment.waveform?.duration_ms,
           !VoiceTranscriber.supportsDuration(Double(ms) / 1_000) {
            transcriptErrors[attachment.id] = VoiceTranscriber.Failure.tooLong.localizedDescription
            return
        }
        transcriptErrors[attachment.id] = nil
        let url = FileManager.default.temporaryDirectory.appending(path: "kowrk-transcript-\(UUID()).m4a")
        if download(attachment, to: url, transcription: language) {
            transcribingVoice = attachment.id
        } else {
            transcriptErrors[attachment.id] = "Не удалось загрузить голосовое."
        }
    }

    @discardableResult
    private func download(_ attachment: Message.Attachment, to url: URL, voice: String? = nil, preview: Bool = false,
                          transcription: TranscriptLanguage? = nil) -> Bool {
        let id = UUID().uuidString
        guard request(Command(type: "download", path: url.path, request_id: id, attachment: attachment)) else { return false }
        downloads[id] = Download(url: url, voice: voice, preview: preview ? attachment : nil,
                                 transcription: transcription.map { (attachment.id, $0) })
        if let voice {
            loadingVoice = voice
            voiceRequest = id
        }
        return true
    }

    func previewImage(_ attachment: Message.Attachment) {
        guard attachment.usesInlinePreview, images[attachment.id] == nil else { return }
        downloadPreview(attachment)
    }

    func previewFile(_ attachment: Message.Attachment) {
        guard attachment.kind == "file" else { return }
        previewError = nil
        filePreview = attachment
        downloadPreview(attachment)
    }

    func previewURL(_ attachment: Message.Attachment) -> URL? { previewFiles[attachment.id] }

    func closePreview() {
        previewError = nil
        for id in Array(previewFiles.keys) where id != filePreview?.id {
            if let url = previewFiles.removeValue(forKey: id) { try? FileManager.default.removeItem(at: url) }
        }
    }

    private func downloadPreview(_ attachment: Message.Attachment) {
        guard previewFiles[attachment.id] == nil,
              !downloads.values.contains(where: { $0.preview?.id == attachment.id }) else { return }
        let suffix = URL(fileURLWithPath: attachment.name).pathExtension
        let safeSuffix = suffix.utf8.count <= 16 && suffix.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        } ? suffix : ""
        let url = FileManager.default.temporaryDirectory
            .appending(path: "kowrk-\(UUID())").appendingPathExtension(safeSuffix.isEmpty ? "dat" : safeSuffix)
        if !download(attachment, to: url, preview: true) {
            if attachment.isImage, images[attachment.id] == nil { failedImages.insert(attachment.id) }
            if filePreview?.id == attachment.id { previewError = "Не удалось загрузить файл" }
        }
    }

    // Decode a downscaled copy: full-size photos can be tens of megabytes.
    private nonisolated static func thumbnail(at url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 320,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private func finishPreview(_ attachment: Message.Attachment, at url: URL) {
        if filePreview?.id == attachment.id { previewFiles[attachment.id] = url }
        else { try? FileManager.default.removeItem(at: url) }
    }

    private func finishDownload(_ event: CoreEvent) {
        guard let id = event.request_id, let target = downloads[id] else { return }
        if event.message == nil, let attachment = target.preview, attachment.usesInlinePreview,
           images[attachment.id] == nil {
            let url = target.url
            // Keep the request registered until decoding finishes to deduplicate downloads and handle sign-out.
            Self.thumbnailQueue.async { [weak self] in
                let pixels = Self.thumbnail(at: url)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.downloads.removeValue(forKey: id) != nil else {
                        try? FileManager.default.removeItem(at: url)
                        return
                    }
                    if let pixels {
                        self.images[attachment.id] = NSImage(cgImage: pixels, size: NSSize(width: pixels.width, height: pixels.height))
                        self.failedImages.remove(attachment.id)
                    } else {
                        self.failedImages.insert(attachment.id)
                    }
                    self.finishPreview(attachment, at: url)
                }
            }
            return
        }
        downloads[id] = nil
        if let transcription = target.transcription {
            let voice = transcription.id
            if let error = event.message {
                try? FileManager.default.removeItem(at: target.url)
                transcribingVoice = nil
                transcriptErrors[voice] = error
                return
            }
            transcriber.start(file: target.url, language: transcription.language) { [weak self] result in
                guard let self else { return }
                transcribingVoice = nil
                switch result {
                case .success(let text): transcripts[voice] = text
                case .failure(let error): transcriptErrors[voice] = error.localizedDescription
                }
            }
            return
        }
        if let voice = target.voice {
            guard voiceRequest == id else {
                try? FileManager.default.removeItem(at: target.url)
                return
            }
            voiceRequest = nil
            loadingVoice = nil
            if event.message == nil {
                do { try playback.play(target.url, id: voice, removeAfterward: true) }
                catch { notice = error.localizedDescription }
            }
        }
        if let attachment = target.preview {
            if let error = event.message {
                try? FileManager.default.removeItem(at: target.url)
                if filePreview?.id == attachment.id { previewError = error }
                if attachment.isImage, images[attachment.id] == nil { failedImages.insert(attachment.id) }
            } else {
                finishPreview(attachment, at: target.url)
            }
            return
        }
        if let error = event.message { notice = error }
    }

    func retryMessage(_ id: String) {
        guard let index = pending.firstIndex(where: { $0.id == id }), request(Command(type: "retry", client_id: id)) else { return }
        pending[index].error = nil
    }

    @discardableResult
    private func request(_ command: Command) -> Bool {
        guard bridge?.send(command) == true else {
            notice = "Ядро Коврика недоступно или команда слишком велика"
            return false
        }
        return true
    }

    @discardableResult
    private func load(_ id: String, before: Int64? = nil, after: Int64? = nil, replacing: Bool = false) -> Bool {
        let requestID = UUID().uuidString
        guard replacing || histories[id]?.loading != true,
              request(Command(type: "history", conversation_id: id, before: before, after: after, request_id: requestID))
        else { return false }
        if replacing { histories[id] = History() }
        histories[id, default: History()].requestID = requestID
        histories[id]?.before = before
        histories[id]?.error = nil
        return true
    }

    private func resumeHistory(in id: String) {
        guard connected, selected == id, let history = histories[id],
              !history.loaded || history.catchup != nil else { return }
        load(id, after: history.catchup)
    }

    private func merge(_ messages: [Message], into id: String) {
        histories[id, default: History()].messages.mergeHistory(messages)
        guard !pending.isEmpty else { return }
        let received = Set(messages.filter { $0.sender.id == user?.id }.map(\.client_id))
        pending.removeAll { received.contains($0.id) }
    }

    private func consume(_ event: CoreEvent) {
        switch event.type {
        case "session":
            user = event.user
            initialized = true
            clearLoginPresentation()
            notice = event.message
            if user == nil {
                pendingRing = nil
                protectedCallPrompt = nil
                phoneReturnRequest = nil
                managedCall = nil
                call.leave()
                call.notes.clearResult()
                dismissIncomingCall()
                connected = false
                profile = nil
                selected = nil
                people = []
                conversations = []
                updateBadge()
                clearSearch()
                histories = [:]
                checklistSubmission = nil
                updatingChecklists.removeAll()
                jump = [:]
                sentReads = [:]
                peerReads = [:]
                presenceUpdates = [:]
                directoryPresenceReady = false
                if signingOut {
                    showsSettings = false
                    waitingCallLink = nil
                    waitingPhoneReturn = nil
                }
                signingOut = false
                chatPreferences = ChatPreferences()
                chatPreferencesKey = nil
                pending = []
                submitting = []
                sendFailure = nil
                attachments = [:]
                playback.stop()
                voiceRequest = nil
                loadingVoice = nil
                transcriber.cancel()
                transcribingVoice = nil
                transcripts = [:]
                transcriptErrors = [:]
                for download in downloads.values
                    where download.voice != nil || download.preview != nil || download.transcription != nil {
                    try? FileManager.default.removeItem(at: download.url)
                }
                downloads = [:]
                filePreview = nil
                closePreview()
                images = [:]
                failedImages = []
                for notice in shownNotifications.keys { notifications.remove(id: notice) }
                shownNotifications = [:]
                reply = [:]
                members = []
                membersAllowed = false
                membersBusy = false
                membersError = nil
                diagnosticsBusy = false
                diagnosticsMessage = nil
                diagnosticReports = nil
            } else if let user {
                let origin = ProcessInfo.processInfo.environment["KOWRK_API_URL"] ?? "https://meet.gdmuz.com"
                let warningKey = "kowrk.legacyOutboxNotice.\(origin)"
                if event.legacy_outbox == true, !UserDefaults.standard.bool(forKey: warningKey) {
                    let text = "На этом Mac есть неотправленные сообщения из старой версии Коврика. Они не отправлены: старая очередь не привязана к аккаунту."
                    notice = [event.message, text].compactMap { $0 }.joined(separator: " ")
                    UserDefaults.standard.set(true, forKey: warningKey)
                }
                let key = ChatPreferences.key(origin: origin, account: user.id)
                if key != chatPreferencesKey {
                    signingOut = false
                    chatPreferences = ChatPreferences.load(key)
                    chatPreferencesKey = key
                }
                notifications.requestPermission()
                if let waitingCallLink { openCallLink(waitingCallLink) }
                if let waitingPhoneReturn { continuePhoneCall(waitingPhoneReturn) }
            }
        case "lists":
            people = (event.users ?? []).filter { $0.id != user?.id }
            directoryPresenceReady = connected
            conversations = (event.conversations ?? []).filter { !$0.isTeam }
            for chat in conversations { rememberPeerRead(chat.peer_read ?? 0, in: chat.id) }
            updateBadge()
            if !conversations.contains(where: { $0.id == selected }) {
                select(conversations.first(where: { $0.id == call.conversationID })?.id ?? orderedConversations.first?.id)
            }
        case "direct":
            guard let chat = event.conversation else { return }
            rememberPeerRead(chat.peer_read ?? 0, in: chat.id)
            if let index = conversations.firstIndex(where: { $0.id == chat.id }) {
                conversations[index] = chat
            } else {
                conversations.insert(chat, at: 0)
            }
            updateBadge()
            select(chat.id)
        case "members":
            membersBusy = false
            if event.forbidden == true {
                membersAllowed = false
                members = []
                diagnosticReports = nil
            } else if let error = event.message {
                membersError = error
            } else {
                membersAllowed = true
                members = event.members ?? []
            }
        case "member":
            loadMembers()
        case "diagnostics":
            diagnosticsBusy = false
            diagnosticsMessage = event.message ?? event.report_id.map { "Отчёт №\($0) отправлен." }
            if membersAllowed, let reports = event.reports { diagnosticReports = reports }
        case "call_return":
            guard let phoneReturnRequest, event.request_id == phoneReturnRequest else { return }
            self.phoneReturnRequest = nil
            guard let id = event.conversation_id else {
                notice = "Не удалось продолжить звонок. Проверьте аккаунт и оставьте Safari на iPhone открытым."
                return
            }
            if event.encrypted == true {
                guard call.conversationID == nil, protectedCallPrompt == nil else { return }
                protectedCallPrompt = .init(conversation: id, returnTicket: event)
                return
            }
            guard call.begin(id, muted: false, requestID: phoneReturnRequest) != nil else { return }
            call.receiveTicket(event, onMicrophone: { [weak self] in
                if let callID = event.call_id {
                    self?.managedCall = Ring(id: callID, conversation: id)
                }
            })
            if conversations.contains(where: { $0.id == id }) { select(id) }
        case "call_handoff":
            call.receivePhoneTransfer(event)
        case "call_ticket":
            if event.request_id == call.attempt, waitingForAnswer {
                waitingForAnswer = false
                ringDeadline?.cancel()
            }
            call.receiveTicket(event)
        case "direct_call_response":
            callResponse(event)
        case "connection":
            receiveConnection(event)
        case "history":
            receiveHistory(event)
        case "search":
            guard let query = event.query, query == searchQuery else { return }
            if let error = event.message {
                notice = error
            } else {
                results = (event.messages ?? []).filter { $0.conversation_id != "team" }
            }
        case "history_error":
            guard let id = event.conversation_id, let requestID = event.request_id,
                  histories[id]?.requestID == requestID else { return }
            histories[id]?.requestID = nil
            histories[id]?.error = event.message
            if histories[id]?.before != nil, histories[id]?.catchup != nil { resumeHistory(in: id) }
        case "read_error":
            if let id = event.conversation_id, sentReads[id] == event.seq { sentReads[id] = nil }
        case "queued", "restored_pending":
            guard let id = event.conversation_id, let client = event.client_id, let kind = event.kind else { return }
            let text = kind == "voice" ? "Голосовое сообщение" : event.text ?? event.name ?? "Файл"
            pending.append(PendingMessage(id: client, conversation: id, text: text, kind: kind, waveform: event.waveform))
            guard event.type == "queued" else { return }
            if kind == "text" {
                submitting.remove(id)
                if draft(in: id) == event.text { setDraft("", in: id) }
                if let failure = sendFailure, failure.conversation == id {
                    if notice == failure.message { notice = nil }
                    sendFailure = nil
                }
            } else if attachments[id]?.first?.bytes != nil {
                // The core accepts one upload per chat and acknowledges it after saving the outbox entry.
                attachments[id]?.removeFirst()
                if attachments[id]?.isEmpty == true { attachments[id] = nil }
                else { sendAttachments(in: id) }
            }
            histories[id, default: History()].latestArrival = client
            if chatSoundsEnabled { playMessageSound(sentSound) }
        case "upload_progress":
            if let id = event.conversation_id, let bytes = event.bytes, attachments[id]?.first?.bytes != nil {
                attachments[id]?[0].bytes = bytes
            }
        case "upload_error":
            if let id = event.conversation_id, attachments[id]?.first?.bytes != nil {
                attachments[id]?[0].bytes = nil
                attachments[id]?[0].error = event.message
            }
        case "downloaded":
            finishDownload(event)
        case "checklist_result":
            guard let id = event.conversation_id else { return }
            switch event.kind {
            case "create":
                if event.request_id == checklistSubmission?.id {
                    checklistSubmission?.sending = false
                    checklistSubmission?.error = event.message
                }
                if let message = event.messages?.first { merge([message], into: id) }
            case "toggle":
                if let seq = event.seq { updatingChecklists.remove(.init(conversation: id, seq: seq)) }
                if let message = event.messages?.first { mergeChecklistUpdate(message) }
                if let error = event.message { notice = error }
            case "read":
                if let message = event.messages?.first { mergeChecklistUpdate(message) }
            default: break
            }
        case "send_error":
            if let id = event.conversation_id {
                submitting.remove(id)
                sendFailure = (id, event.message)
            }
            notice = event.message
        case "login_url":
            showLogin(event)
        case "login_error":
            clearLoginPresentation()
            notice = event.message
        case "sign_out_error":
            signingOut = false
            notice = event.message
        case "error", "fatal":
            initialized = true
            notice = event.message
        case "wire":
            guard let wire = event.event else { return }
            receiveWire(wire)
        default: break
        }
    }

    private func receiveConnection(_ event: CoreEvent) {
        if connected, event.connected != true {
            DiagnosticLog.shared.record(.workspaceDisconnected)
        }
        connected = event.connected == true
        if !connected { dismissIncomingCall() }
        if connected {
            if let ring = managedCall, waitingForAnswer, let attempt = call.attempt {
                sendCallAction("ticket", for: ring, requestID: attempt)
            }
            failedImages.removeAll()
            refresh()
            if let selected { resumeHistory(in: selected) }
        } else {
            sentReads = [:]
            presenceUpdates = [:]
            directoryPresenceReady = false
            let loaded = histories.keys.filter { histories[$0]?.loaded == true }
            for id in loaded where histories[id]?.catchup == nil {
                let cursor = histories[id]?.messages.last?.seq ?? 0
                histories[id]?.catchup = cursor
            }
        }
    }

    private func receiveHistory(_ event: CoreEvent) {
        guard let id = event.conversation_id, let messages = event.messages,
              let requestID = event.request_id, histories[id]?.requestID == requestID else { return }
        merge(messages, into: id)
        histories[id]?.loaded = true
        histories[id]?.requestID = nil
        histories[id]?.before = nil
        if let seq = jump[id] {
            jump[id] = nil
            histories[id]?.more = messages.count == 50
            histories[id]?.catchup = seq
            if history(in: id).messages.containsSequence(seq) { histories[id]?.focusSequence = seq }
        } else if let cursor = event.after {
            let next = messages.last?.seq ?? cursor
            let more = messages.count == 50 && next > cursor
            histories[id]?.catchup = more ? next : nil
        } else {
            histories[id]?.more = messages.count == 50
        }
        resumeHistory(in: id)
    }

    private func receiveWire(_ wire: CoreEvent.Wire) {
        switch wire.type {
        case "checklist":
            if case let .message(message) = wire.message { mergeChecklistUpdate(message) }
        case "message":
            if case let .message(message) = wire.message {
                let id = message.conversation_id
                guard id != "team" else { return }
                let fresh = histories[id]?.messages.containsSequence(message.seq) != true
                if fresh, message.seq > (histories[id]?.messages.last?.seq ?? 0),
                   !pending.contains(where: { $0.id == message.client_id }) {
                    histories[id, default: History()].latestArrival = message.client_id
                }
                if fresh, message.sender.id != user?.id {
                    let viewing = isViewing(id)
                    let muted = isMuted(id)
                    let sound = ChatNotification.incomingSound(enabled: chatSoundsEnabled, muted: muted, viewing: viewing)
                    if sound == .inApp { playMessageSound(receivedSound) }
                    if !viewing, !muted {
                        let notice = "message-\(id)-\(message.seq)"
                        shownNotifications[notice] = message.seq
                        notifications.show(id: notice,
                                           title: message.sender.name,
                                           body: message.kind == "voice" ? "Голосовое сообщение" :
                                               message.kind == "file" ? "Новое вложение" : "Новое сообщение",
                                           audible: sound == .system)
                    }
                    if !viewing, let index = conversations.firstIndex(where: { $0.id == id }) {
                        conversations[index].unread = (conversations[index].unread ?? 0) + 1
                        updateBadge()
                    }
                }
                bump(id, at: message.created_at)
                merge([message], into: message.conversation_id)
                if !conversations.contains(where: { $0.id == message.conversation_id }) { refresh() }
            }
        case "read":
            if let id = wire.conversation_id, let seq = wire.seq,
               let reader = wire.reader_id, reader != user?.id {
                rememberPeerRead(seq, in: id)
            }
        case "presence":
            if let id = wire.user_id, id != user?.id, let online = wire.online {
                presenceUpdates[id] = Presence(online: online, lastSeen: wire.last_seen)
            }
        case "direct_call":
            handleDirectCall(wire)
        case "call":
            guard let id = wire.conversation_id, id != "team" else { return }
            if let index = conversations.firstIndex(where: { $0.id == wire.conversation_id }) {
                conversations[index].call_active = wire.active == true
            } else {
                refresh()
            }
            guard incomingRingID == nil, connected, incomingAlert.receive(id, active: wire.active == true,
                                                    incoming: wire.incoming == true,
                                                    currentCall: call.conversationID) else { return }
            showIncomingCall()
        case "error":
            if case let .error(error) = wire.message {
                if let index = pending.firstIndex(where: { $0.id == wire.client_id }) {
                    pending[index].error = error
                } else {
                    notice = error
                }
            }
        default: break
        }
    }
}
