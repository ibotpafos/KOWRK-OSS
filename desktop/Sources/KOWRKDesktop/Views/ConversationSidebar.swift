import SwiftUI

struct ConversationSidebar: View {
    let store: WorkspaceStore
    @Binding var search: String
    @FocusState.Binding var searchFocused: Bool
    let newConversation: () -> Void

    private var chats: [Conversation] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.orderedConversations.filter { chat in
            query.isEmpty || chat.title.localizedStandardContains(query)
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            Color.clear
                .frame(height: 27)
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
                .allowsWindowActivationEvents(true)
                .accessibilityHidden(true)
            searchField
                .padding(.horizontal, WorkspaceTheme.chatInset)
            conversationList
            footer
        }
        .background(WorkspaceTheme.sidebar)
        .task(id: search) {
            let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
            guard query.count >= 2, store.user != nil else {
                store.clearSearch()
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            store.search(query)
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Поиск по чатам и сообщениям", text: $search)
                .textFieldStyle(.plain)
                .accessibilityIdentifier("sidebar-search-field")
                .focused($searchFocused)
                .onExitCommand {
                    search = ""
                    searchFocused = false
                }
            if !search.isEmpty {
                Button("Очистить поиск", systemImage: "xmark.circle.fill") {
                    search = ""
                    searchFocused = true
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .workspacePanel(radius: 16)
    }

    private var conversationList: some View {
        let entries = chats
        return List(selection: Binding(get: { store.selected }, set: store.select)) {
            if !store.results.isEmpty {
                SwiftUI.Section("Сообщения") {
                    ForEach(store.results, id: \.client_id) { message in
                        Button {
                            store.open(message)
                            search = ""
                        } label: {
                            resultRow(message)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("chat-search-result-\(message.client_id)")
                    }
                }
            }
            ForEach(entries) { chat in
                let last = store.lastMessage(chat.id)
                HStack(spacing: 10) {
                    WorkspaceAvatar(name: chat.title, team: chat.isTeam, size: 38)
                        .overlay(alignment: .bottomTrailing) {
                            if store.presence(for: chat)?.online == true {
                                Circle().fill(WorkspaceTheme.online)
                                    .overlay { Circle().strokeBorder(WorkspaceTheme.sidebar, lineWidth: 2) }
                                    .frame(width: 11, height: 11)
                                    .accessibilityLabel("В сети")
                            }
                        }
                        .overlay(alignment: .topTrailing) {
                            if chat.unreadCount > 0 {
                                UnreadBadge(count: chat.unreadCount).offset(x: 4, y: -4)
                            }
                        }
                    VStack(alignment: .leading, spacing: 2) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 5) {
                                Text(chat.title).fontWeight(.medium).lineLimit(1)
                                if store.isPinned(chat.id) {
                                    Image(systemName: "pin.fill").accessibilityLabel("Закреплён")
                                }
                                if store.isMuted(chat.id) {
                                    Image(systemName: "bell.slash").accessibilityLabel("Уведомления отключены")
                                }
                                Spacer(minLength: 2)
                                if let last {
                                    Text(last.date, style: .time)
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .fixedSize()
                                }
                            }
                            Text(chat.title).fontWeight(.medium).lineLimit(1)
                        }
                        let draft = store.draft(in: chat.id).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !chat.call_active, !draft.isEmpty {
                            Text("Черновик: \(draft)")
                                .font(.caption)
                                .foregroundStyle(WorkspaceTheme.accent)
                                .lineLimit(1)
                        } else {
                            Text(chat.call_active ? "Идёт звонок" : last?.preview ?? "Переписка")
                                .font(.caption)
                                .foregroundStyle(chat.call_active ? WorkspaceTheme.online : .secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.vertical, 5)
                .contentShape(Rectangle())
                .contextMenu {
                    Button(store.isPinned(chat.id) ? "Открепить чат" : "Закрепить чат",
                           systemImage: store.isPinned(chat.id) ? "pin.slash" : "pin") {
                        store.togglePin(chat.id)
                    }
                    Button(store.isMuted(chat.id) ? "Включить уведомления" : "Без уведомлений",
                           systemImage: store.isMuted(chat.id) ? "bell" : "bell.slash") {
                        store.toggleMute(chat.id)
                    }
                }
                .tag(chat.id)
            }
        }
        .listStyle(.sidebar)
        .tint(.gray)
        .scrollContentBackground(.hidden)
        .overlay {
            if entries.isEmpty && store.results.isEmpty {
                Text(search.isEmpty ? "Диалогов пока нет" : "Ничего не найдено")
                    .font(.callout).foregroundStyle(.secondary).allowsHitTesting(false)
            }
        }
    }

    private func resultRow(_ message: Message) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(store.conversations.first { $0.id == message.conversation_id }?.title ?? "Диалог")
                    .font(.caption.weight(.semibold))
                Spacer(minLength: 4)
                Text(message.date, style: .date)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text("\(message.sender.name): \(message.preview)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var footer: some View {
        VStack(spacing: 12) {
            Button("Новый чат", systemImage: "plus", action: newConversation)
                .buttonStyle(WorkspacePrimaryButton())
                .help("Новый чат · ⌘N")
            Divider()
            HStack(spacing: 9) {
                if let user = store.user {
                    WorkspaceAvatar(name: user.name, size: 30)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(user.name).fontWeight(.medium).lineLimit(1)
                        Label {
                            Text(store.connected ? "На связи" : "Подключение…")
                        } icon: {
                            Circle()
                                .fill(store.connected ? WorkspaceTheme.online : .secondary)
                                .frame(width: 5, height: 5)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
                Spacer(minLength: 0)
                Button {
                    store.showsSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Настройки")
                .help("Настройки · ⌘,")
            }
        }
        .padding(.horizontal, WorkspaceTheme.chatInset)
        .padding(.bottom, WorkspaceTheme.chatInset)
    }
}
