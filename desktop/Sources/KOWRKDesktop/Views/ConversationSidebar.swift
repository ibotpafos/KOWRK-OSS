import AppKit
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
        .background(WorkspaceTheme.sidebar, in: .rect(cornerRadius: WorkspaceTheme.chatPanelRadius))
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
        WorkspaceSearchBar {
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
                .buttonStyle(WorkspaceActionButtonStyle(iconOnly: true))
                .foregroundStyle(.secondary)
            }
        }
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
                let selected = store.selected == chat.id
                HStack(spacing: 12) {
                    WorkspaceAvatar(name: chat.title, team: chat.isTeam, size: 36)
                        .overlay(alignment: .bottomTrailing) {
                            if store.presence(for: chat)?.online == true {
                                Circle().fill(WorkspaceTheme.online)
                                    .overlay {
                                        Circle().strokeBorder(selected ? WorkspaceTheme.selected : WorkspaceTheme.sidebar, lineWidth: 2)
                                    }
                                    .frame(width: 11, height: 11)
                                    .accessibilityLabel("В сети")
                            }
                        }
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text(chat.title)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(Color.primary)
                                .lineLimit(1)
                                .accessibilityIdentifier("sidebar-chat-title-\(chat.id)")
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if store.isPinned(chat.id) {
                                Image(systemName: "pin.fill").accessibilityLabel("Закреплён")
                            }
                            if store.isMuted(chat.id) {
                                Image(systemName: "bell.slash").accessibilityLabel("Уведомления отключены")
                            }
                            if let last {
                                Text(last.date, style: .time)
                                    .monospacedDigit()
                                    .fixedSize()
                                    .accessibilityIdentifier("sidebar-chat-time-\(chat.id)")
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        let draft = store.draft(in: chat.id).trimmingCharacters(in: .whitespacesAndNewlines)
                        HStack(spacing: 6) {
                            Text(chat.call_active ? "Идёт звонок" : draft.isEmpty ? last?.preview ?? "Переписка" : "Черновик: \(draft)")
                                .font(.caption)
                                .foregroundStyle(chat.call_active ? WorkspaceTheme.online : draft.isEmpty ? .secondary : WorkspaceTheme.accent)
                                .lineLimit(1)
                                .accessibilityIdentifier("sidebar-chat-preview-\(chat.id)")
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if chat.unreadCount > 0 {
                                UnreadBadge(count: chat.unreadCount).fixedSize()
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(selected ? WorkspaceTheme.selected : .clear, in: .rect(cornerRadius: WorkspaceTheme.radius))
                .padding(.horizontal, WorkspaceTheme.chatInset)
                .padding(.vertical, 2)
                .background {
                    if chat.id == entries.first?.id {
                        SidebarSelectionAppearance()
                    }
                }
                .contentShape(Rectangle())
                .listRowInsets(EdgeInsets())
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
        .tint(.clear)
        .scrollContentBackground(.hidden)
        .overlay {
            if entries.isEmpty && store.results.isEmpty {
                WorkspaceStateLabel(title: search.isEmpty ? "Диалогов пока нет" : "Ничего не найдено",
                                    symbol: search.isEmpty ? "bubble.left.and.bubble.right" : "magnifyingglass")
                    .allowsHitTesting(false)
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
            Button(action: newConversation) {
                Label("Новый чат", systemImage: "plus")
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .foregroundStyle(WorkspaceTheme.accentInk)
                    .background(WorkspaceTheme.action, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.borderless)
            .help("Новый чат · ⌘N")
            Divider()
            HStack(spacing: 9) {
                if let user = store.user {
                    let status = store.connected ? "На связи" : "Подключение…"
                    Button { store.profile = .account } label: {
                        HStack(spacing: 9) {
                            WorkspaceAvatar(name: user.name, size: 30)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(user.name).fontWeight(.medium).lineLimit(1)
                                Label {
                                    Text(status)
                                } icon: {
                                    Circle()
                                        .fill(store.connected ? WorkspaceTheme.online : .secondary)
                                        .frame(width: 5, height: 5)
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(user.name)
                    .accessibilityValue(status)
                    .help("Мой профиль")
                    .accessibilityIdentifier("sidebar-profile")
                }
                Button("Настройки", systemImage: "gearshape") { store.showsSettings = true }
                    .labelStyle(.iconOnly)
                    .buttonStyle(WorkspaceActionButtonStyle(iconOnly: true))
                    .foregroundStyle(.secondary)
                    .help("Настройки · ⌘,")
            }
        }
        .padding(.horizontal, WorkspaceTheme.chatInset)
        .padding(.bottom, WorkspaceTheme.chatInset)
    }
}

private struct SidebarSelectionAppearance: NSViewRepresentable {
    func makeNSView(context: Context) -> Marker { Marker() }

    func updateNSView(_ view: Marker, context: Context) {}

    final class Marker: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            var ancestor = superview
            while let view = ancestor {
                if let list = view as? NSTableView {
                    // The SwiftUI row draws the selection; AppKit still manages navigation.
                    list.selectionHighlightStyle = .none
                    return
                }
                ancestor = view.superview
            }
        }
    }
}
