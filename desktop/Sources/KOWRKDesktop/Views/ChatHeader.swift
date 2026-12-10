import SwiftUI

struct ChatHeader: View {
    let chat: Conversation
    let presence: Presence?
    @Binding var query: String
    let refresh: () -> Void
    let latest: () -> Void
    let callEnabled: Bool
    let openProfile: () -> Void
    let placeCall: (Bool) -> Void
    let protectedCall: () -> Void
    let sendCallLink: () -> Void
    let copyCallLink: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsSearch = false
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Group {
                    if chat.peer_id != nil {
                        Button(action: openProfile) { identity }
                            .buttonStyle(.borderless)
                            .foregroundStyle(Color.primary)
                            .workspaceGlass(in: Capsule(), interactive: true)
                            .help("Профиль собеседника")
                            .accessibilityIdentifier("chat-contact-profile")
                    } else {
                        identity.workspaceGlass(in: Capsule())
                    }
                }
                .layoutPriority(1)

                Spacer(minLength: 12)
                    .frame(height: 46)
                    .contentShape(Rectangle())
                    .gesture(WindowDragGesture())
                    .allowsWindowActivationEvents(true)

                WorkspaceActionBar {
                    Group {
                        Button("Позвонить", systemImage: "phone") { placeCall(false) }.help("Позвонить")
                        Button("Видеозвонок", systemImage: "video") { placeCall(true) }.help("Видеозвонок")
                    }
                    .disabled(!callEnabled)
                    Button("Поиск в чате", systemImage: "magnifyingglass", action: toggleSearch)
                        .keyboardShortcut("f")
                        .accessibilityIdentifier("chat-search-toggle")
                        .help("Поиск в чате · ⌘F")
                    Menu("Действия чата", systemImage: "ellipsis") {
                        Button("Отправить ссылку на звонок", systemImage: "paperplane", action: sendCallLink)
                        Button("Защищённый звонок…", systemImage: "lock.shield", action: protectedCall)
                            .disabled(!callEnabled)
                        Button("Скопировать ссылку на звонок", systemImage: "link", action: copyCallLink)
                        Divider()
                        Button("Обновить историю", systemImage: "arrow.clockwise", action: refresh)
                        Button("К последнему сообщению", systemImage: "arrow.down", action: latest)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .frame(minWidth: 44)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(WorkspaceActionButtonStyle(iconOnly: true))
                .fixedSize(horizontal: true, vertical: false)
            }

            if showsSearch {
                WorkspaceSearchBar {
                    TextField("Поиск в загруженных сообщениях", text: $query)
                        .textFieldStyle(.plain)
                        .accessibilityIdentifier("chat-search-field")
                        .focused($searching)
                        .defaultFocus($searching, true)
                        .onExitCommand(perform: toggleSearch)
                    Button("Закрыть поиск", systemImage: "xmark", action: toggleSearch)
                        .labelStyle(.iconOnly)
                        .buttonStyle(WorkspaceActionButtonStyle(iconOnly: true))
                }
                .transition(.opacity.combined(with: .offset(y: -5)))
            }
        }
        .workspaceGlassGroup()
        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: showsSearch)
        .padding(.horizontal, WorkspaceTheme.chatInset)
        .padding(.top, 10)
        .padding(.bottom, 5)
    }

    private var identity: some View {
        HStack(spacing: 9) {
            WorkspaceAvatar(name: chat.title, team: chat.isTeam, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(chat.title).font(.headline).lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("chat-header-title")
                ChatPresenceLabel(chat: chat, presence: presence)
                    .font(.caption)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 46)
        .contentShape(Capsule())
    }

    private func toggleSearch() {
        showsSearch.toggle()
        if showsSearch { searching = true } else { query = "" }
    }
}

struct ChatPresenceLabel: View {
    let chat: Conversation
    let presence: Presence?

    var body: some View {
        if chat.call_active {
            Text("Идёт звонок").foregroundStyle(WorkspaceTheme.online)
        } else if let presence {
            if presence.online {
                Text("В сети").foregroundStyle(WorkspaceTheme.online)
            } else if let lastSeen = presence.lastSeen {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    let format = Date.RelativeFormatStyle(presentation: .named, locale: Locale(identifier: "ru_RU"))
                    Text(context.date.timeIntervalSince(lastSeen) < 60 ? "Был(а) в сети только что" :
                        "Был(а) в сети \(lastSeen.formatted(format))")
                }
                .foregroundStyle(.secondary)
            } else {
                Text("Не в сети").foregroundStyle(.secondary)
            }
        } else {
            Text(chat.isTeam ? "Командный чат" : "Личная переписка").foregroundStyle(.secondary)
        }
    }

}
