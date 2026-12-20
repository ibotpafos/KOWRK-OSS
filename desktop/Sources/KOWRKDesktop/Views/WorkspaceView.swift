import SwiftUI

struct WorkspaceView: View {
    let store: WorkspaceStore
    @Binding var appearance: WorkspaceAppearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsConnectionHint = false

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
                    .coveredByWorkspaceOverlay(store.showsSettings)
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
            VStack(spacing: 12) {
                ProgressView("Подключаемся к Коврику…")
                if showsConnectionHint {
                    Text("Подключение занимает больше времени, чем обычно. Проверьте интернет или VPN. Коврик повторяет попытку автоматически.")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                        .padding(.horizontal, 16)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                showsConnectionHint = true
            }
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
                CallNotesStatusView(notes: store.call.notes, resumeRecording: store.call.startRecording)
                let callID = store.call.conversationID
                ZStack {
                    workspace
                        .coveredByWorkspaceOverlay(store.call.showsStage)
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
            WorkspaceConversationsView(store: store)
        }
    }

    private var signIn: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("Коврик")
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

extension View {
    // Preserve the view's state while another panel covers it.
    func coveredByWorkspaceOverlay(_ covered: Bool) -> some View {
        opacity(covered ? 0 : 1)
            .allowsHitTesting(!covered)
            .disabled(covered)
            .accessibilityHidden(covered)
    }
}
