import AppKit
import SwiftUI

struct WorkspaceView: View {
    let store: WorkspaceStore
    @Binding var appearance: WorkspaceAppearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @State private var choosingPerson = false

    var body: some View {
        @Bindable var store = store
        VStack(spacing: 0) {
            if let notice = store.notice {
                HStack {
                    Label(notice, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Закрыть", systemImage: "xmark") { store.notice = nil }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
                .padding(.horizontal, WorkspaceTheme.inset)
                .padding(.vertical, 10)
                .background(.orange.opacity(0.08))
                Divider()
            }
            ZStack {
                workspaceContent
                    .opacity(store.showsSettings ? 0 : 1)
                    .allowsHitTesting(!store.showsSettings)
                    .disabled(store.showsSettings)
                    .accessibilityHidden(store.showsSettings)
                if store.showsSettings {
                    WorkspaceSettingsView(store: store, appearance: $appearance, sounds: store.call.sounds)
                }
            }
        }
        .background(WorkspaceTheme.background.ignoresSafeArea())
        .sheet(item: $store.protectedCallPrompt) { prompt in
            ProtectedCallSheet(incoming: prompt.incomingID != nil, returning: prompt.returnTicket != nil) { key in
                store.confirmProtectedCall(prompt, key: key)
            }
        }
        .sheet(item: $store.filePreview, onDismiss: store.closePreview) { attachment in
            AttachmentPreview(attachment: attachment, store: store)
        }
    }

    @ViewBuilder private var workspaceContent: some View {
        if !store.initialized {
            ProgressView("Подключаемся к KOWRK…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.user != nil {
            VStack(spacing: 0) {
                if let error = store.call.error {
                    HStack {
                        Text(error).foregroundStyle(.orange)
                        Spacer()
                        Button("Закрыть", systemImage: "xmark") { store.call.error = nil }
                            .labelStyle(.iconOnly)
                    }
                    .padding(.horizontal, WorkspaceTheme.inset)
                    .padding(.vertical, 6)
                }
                callNotesStatus
                let callID = store.call.conversationID
                ZStack {
                    workspace
                        .opacity(store.call.showsStage ? 0 : 1)
                        .allowsHitTesting(!store.call.showsStage)
                        .disabled(store.call.showsStage)
                        .accessibilityHidden(store.call.showsStage)
                    if store.call.showsStage, let callID {
                        WorkspaceCallPanel(store: store, chat: store.conversations.first { $0.id == callID })
                            .id(callID)
                            .transition(.opacity)
                            .zIndex(1)
                    }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: store.call.showsStage)
            }
        } else {
            signIn
        }
    }

    @ViewBuilder private var callNotesStatus: some View {
        let notes = store.call.notes
        if notes.recording || notes.isPaused || notes.processing || notes.error != nil || notes.files != nil {
            HStack(spacing: 9) {
                if notes.recording || notes.isPaused {
                    let duration = Duration.seconds(notes.recordingSeconds).formatted(.time(pattern: .minuteSecond))
                    if notes.isPaused {
                        Label("Пауза записи · \(duration). Звонок продолжается", systemImage: "pause.circle")
                            .foregroundStyle(.orange)
                        Button("Продолжить запись", action: store.call.startRecording)
                    } else {
                        Label(notes.captureWarning ? "Звук поступает не со всех дорожек · \(duration)"
                              : "Записано \(duration)",
                              systemImage: notes.captureWarning ? "exclamationmark.circle" : "record.circle.fill")
                            .foregroundStyle(notes.captureWarning ? .orange : .red)
                            .accessibilityIdentifier("call-recording-status")
                    }
                } else if notes.processing {
                    ProgressView().controlSize(.small)
                    Text("Расшифровка и итоги готовятся на Mac…")
                } else if let error = notes.error {
                    Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    if notes.canRetry { Button("Повторить", action: notes.retry) }
                } else if let files = notes.files {
                    Button("Итоги звонка") { NSWorkspace.shared.open(files.draft) }
                    Button("Расшифровка") { NSWorkspace.shared.open(files.transcript) }
                }
                Spacer()
                if !notes.recording, !notes.isPaused, let folder = notes.folder {
                    Button("Открыть папку записи") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                }
                if !notes.recording && !notes.isPaused && !notes.processing {
                    Button("Скрыть итоги", systemImage: "xmark", action: notes.clearResult)
                        .labelStyle(.iconOnly)
                }
            }
            .font(.callout)
            .padding(8)
        }
    }

    private var workspace: some View {
        VStack(spacing: 0) {
            if let id = store.call.conversationID, !store.call.showsStage {
                HStack {
                    Label(store.waitingForAnswer ? "Вызов…" : "Звонок", systemImage: "phone.fill")
                    Text(store.conversations.first { $0.id == id }?.title ?? "")
                        .lineLimit(1)
                    Spacer()
                    if let room = store.call.room {
                        WorkspaceCallStatus(room: room, call: store.call)
                    }
                    WorkspaceActionBar {
                        Button("Вернуться к звонку") { store.call.showsStage = true }
                        Button("Завершить звонок", systemImage: "phone.down.fill", action: store.call.leave)
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.red)
                            .help("Завершить звонок")
                    }
                    .buttonStyle(WorkspaceActionButtonStyle())
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                Divider()
            }
            conversations
        }
    }

    private var conversations: some View {
        HSplitView {
            ConversationSidebar(store: store, search: $search, searchFocused: $searchFocused) { choosingPerson = true }
                .frame(minWidth: 290, maxWidth: 380, maxHeight: .infinity)
                .ignoresSafeArea(.container, edges: .top)
                .anchorPreference(key: ChatPaneBounds.self, value: .bounds) { [.sidebar: $0] }
            Group {
                if let chat = store.activeChat {
                    ConversationView(chat: chat, store: store)
                        .id(chat.id)
                } else {
                    WorkspaceStateLabel(title: "Выберите диалог", symbol: "bubble.left.and.bubble.right")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)
            // HSplitView reserves the title bar independently for each pane.
            .ignoresSafeArea(.container, edges: .top)
            .anchorPreference(key: ChatPaneBounds.self, value: .bounds) { [.conversation: $0] }
        }
        // Cover the native divider's stroke and keep its resize hit area.
        .overlayPreferenceValue(ChatPaneBounds.self) { bounds in
            GeometryReader { geometry in
                if let sidebar = bounds[.sidebar], let conversation = bounds[.conversation] {
                    let leading = geometry[sidebar].maxX
                    let trailing = geometry[conversation].minX
                    if trailing > leading {
                        Rectangle()
                            .fill(WorkspaceTheme.background)
                            .frame(width: trailing - leading)
                            .offset(x: leading)
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .ignoresSafeArea(.container, edges: .top)
        .focusedSceneValue(\.searchConversations) { searchFocused = true }
        .focusedSceneValue(\.startConversation) { choosingPerson = true }
        .sheet(isPresented: $choosingPerson) {
            NewConversationView(people: store.people) { person in
                searchFocused = false
                search = ""
                store.direct(person)
            }
        }
        .onDisappear {
            search = ""
            searchFocused = false
            choosingPerson = false
        }
    }

    private var signIn: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("KOWRK")
                .font(.system(size: 32, weight: .bold))
                .tracking(-1)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 6) {
                Text("Рабочая площадка команды").font(.title3.weight(.semibold))
                Text(store.waitingCallLink == nil ? "Доступ по приглашению через gdmuz.com" :
                    "Войдите, чтобы подключиться к звонку по ссылке")
                    .foregroundStyle(.secondary)
            }
            if store.loginBusy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Завершите вход в системном окне").foregroundStyle(.secondary)
                }
                Button("Отменить", action: store.cancelLogin).workspaceGlassButton()
            } else {
                WorkspaceActionBar {
                    Button("Войти через gdmuz.com", systemImage: "arrow.up.right", action: store.login)
                        .foregroundStyle(WorkspaceTheme.accent)
                        .keyboardShortcut(.defaultAction)
                }
                .buttonStyle(WorkspaceActionButtonStyle())
            }
        }
        .padding(28)
        .frame(width: 370, alignment: .leading)
        .workspaceGlass(in: .rect(cornerRadius: WorkspaceTheme.chatPanelRadius))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ChatPaneBounds: PreferenceKey {
    enum Pane { case sidebar, conversation }
    static let defaultValue: [Pane: Anchor<CGRect>] = [:]

    static func reduce(value: inout [Pane: Anchor<CGRect>], nextValue: () -> [Pane: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}
