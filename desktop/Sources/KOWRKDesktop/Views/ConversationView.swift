import SwiftUI

struct ConversationView: View {
    let chat: Conversation
    let store: WorkspaceStore
    var hidePanel: (() -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var windowActive
    @Environment(\.isEnabled) private var chatEnabled
    @FocusState private var composing: Bool
    @State private var nearBottom = true
    @State private var scroll = ScrollPosition(edge: .bottom)
    @State private var search = ""
    @State private var visibility = MessageVisibility()
    @State private var olderAnchor: Int64?

    private var chatHistory: WorkspaceStore.History { store.history(in: chat.id) }
    private var arrivalAnimation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.20) }
    private var arrivalTransition: AnyTransition {
        .asymmetric(insertion: .opacity.combined(with: .offset(y: 6)), removal: .identity)
    }

    private var pending: [PendingMessage] { store.pending.filter { $0.conversation == chat.id } }
    private var readsEnabled: Bool {
        windowActive && chatEnabled && store.connected
            && search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var firstUnread: Int64? {
        guard chat.unreadCount > 0, search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let cursor = store.readCursor(chat.id)
        return chatHistory.messages.firstIncoming(after: cursor, excluding: store.user?.id)
    }

    private var unreadDivider: some View {
        HStack(spacing: 8) {
            Rectangle().fill(WorkspaceTheme.hairline)
            Text("Новые сообщения")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(WorkspaceTheme.accent)
                .fixedSize()
            Rectangle().fill(WorkspaceTheme.hairline)
        }
        .padding(.vertical, 4)
        .accessibilityLabel("Новые сообщения")
    }

    var body: some View {
        ScrollViewReader { proxy in
            conversation {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    proxy.scrollTo("history-end", anchor: .bottom)
                }
            }
        }
    }

    private func conversation(jumpToLatest: @escaping () -> Void) -> some View {
        history
        .safeAreaInset(edge: .top, spacing: 0) { header(jumpToLatest: jumpToLatest) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ChatComposer(chatID: chat.id, store: store, composing: $composing)
                .overlay(alignment: .topTrailing) {
                    if !nearBottom {
                        Button("К последнему сообщению", systemImage: "arrow.down", action: jumpToLatest)
                            .labelStyle(.iconOnly)
                            .buttonStyle(WorkspaceActionButtonStyle(iconOnly: true))
                            .workspaceGlass(in: Circle(), interactive: true)
                            .accessibilityIdentifier("chat-jump-to-latest")
                            .help("К последнему сообщению")
                            .padding(.trailing, WorkspaceTheme.chatInset)
                            .padding(.bottom, 6)
                            .alignmentGuide(.top) { $0[.bottom] }
                    }
                }
        }
        .background(WorkspaceTheme.background)
        .onChange(of: readsEnabled, initial: true) { _, enabled in
            visibility.readsEnabled = enabled
            if enabled { scheduleVisibleRead() }
        }
    }

    @ViewBuilder private func header(jumpToLatest: @escaping () -> Void) -> some View {
        if let hidePanel {
            HStack {
                Label(chat.title, systemImage: "bubble.left")
                    .font(.headline)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Свернуть чат", systemImage: "minus", action: hidePanel)
                    .labelStyle(.iconOnly)
                    .buttonStyle(WorkspaceActionButtonStyle(iconOnly: true))
                    .help("Свернуть чат · Esc")
            }
            .padding(.leading, 14)
            .padding(.trailing, 4)
            .workspaceGlass(in: Capsule())
            .padding(WorkspaceTheme.chatInset)
        } else {
            ChatHeader(chat: chat, presence: store.presence(for: chat), query: $search,
                       refresh: retryHistory, latest: jumpToLatest,
                       callEnabled: store.canPlaceCall,
                       openProfile: { store.profile = .contact },
                       placeCall: { store.placeCall(chat.id, video: $0) },
                       protectedCall: { store.promptProtectedCall(chat.id) },
                       sendCallLink: { store.sendCallLink(chat.id) },
                       copyCallLink: { store.copyCallLink(chat.id) })
        }
    }

    @ViewBuilder private var history: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let unread = firstUnread
        let calendar = Calendar.current
        let ownID = store.user?.id
        let messages = query.isEmpty ? chatHistory.messages : chatHistory.messages.filter {
            $0.preview.localizedStandardContains(query)
        }
        let noMatches = !query.isEmpty && messages.isEmpty
        ZStack {
            scrollWithoutBars {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        if let error = chatHistory.error, !noMatches {
                            Text(error).foregroundStyle(.secondary)
                            Button("Повторить", action: retryHistory)
                        } else if query.isEmpty, chatHistory.more {
                            Button(action: loadEarlier) {
                                if chatHistory.loading {
                                    ProgressView().controlSize(.small)
                                        .accessibilityLabel("Загружается история")
                                } else {
                                    Text("Ранние сообщения")
                                }
                            }
                            .frame(minHeight: 26)
                            .buttonStyle(.borderless)
                            .disabled(chatHistory.loading)
                            .onScrollVisibilityChange(threshold: 0.7) { visible in
                                if visible { DispatchQueue.main.async { loadEarlier() } }
                            }
                        } else if chatHistory.loading, !noMatches {
                            ProgressView().controlSize(.small).padding(8)
                        }
                        ForEach(messages) { message in
                            let previous = messages.message(beforeSequence: message.seq)
                            let sameDay = previous.map { calendar.isDate($0.date, inSameDayAs: message.date) } ?? false
                            let grouped = sameDay && previous.map {
                                $0.sender.id == message.sender.id && (0...120).contains(message.date.timeIntervalSince($0.date))
                            } == true
                            VStack(spacing: 4) {
                                if !sameDay {
                                    Text(message.date.formatted(date: .abbreviated, time: .omitted))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 4)
                                        .background(WorkspaceTheme.field, in: Capsule())
                                        .padding(.vertical, 6)
                                }
                                if message.seq == unread {
                                    unreadDivider
                                }
                                let own = message.sender.id == ownID
                                MessageBubble(message: message, store: store, own: own,
                                              showReceipt: own && !chat.isTeam,
                                              showAuthor: !own && chat.isTeam && !grouped,
                                              grouped: grouped)
                                    .padding(.top, sameDay && !grouped ? 4 : 0)
                            }
                            .transition(arrivalTransition)
                            .id(message.seq)
                        }
                        ForEach(query.isEmpty ? pending : []) { message in
                            ChatBubble(own: true) {
                                if message.kind == "text" {
                                    Text(CallLink.conversation(in: message.text) == nil ? message.text : "Приглашение в звонок")
                                        .textSelection(.enabled)
                                } else if let waveform = message.waveform {
                                    VoiceWaveformBars(samples: waveform.samples).frame(width: 144)
                                } else {
                                    Label(message.text, systemImage: message.kind == "voice" ? "waveform" : "doc")
                                }
                                if let error = message.error {
                                    Text(error).font(.caption).foregroundStyle(.orange)
                                    Button("Повторить") { store.retryMessage(message.id) }
                                        .buttonStyle(.borderless)
                                } else {
                                    Label("Отправляется", systemImage: "clock")
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            .transition(arrivalTransition)
                        }
                        Color.clear
                            .frame(height: 0)
                            .padding(.bottom, WorkspaceTheme.chatInset)
                            .id("history-end")
                            .accessibilityHidden(true)
                    }
                    .scrollTargetLayout()
                    .frame(maxWidth: .infinity)
                    .padding([.top, .horizontal], WorkspaceTheme.chatInset)
                    .animation(query.isEmpty && nearBottom ? arrivalAnimation : nil, value: chatHistory.latestArrival)
                }
            }
            .accessibilityIdentifier("chat-history-scroll")
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            .scrollPosition($scroll)
            .onScrollTargetVisibilityChange(idType: Int64.self, threshold: 0.5) {
                visibility.ids = Set($0)
                scheduleVisibleRead()
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.visibleRect.maxY >= geometry.contentSize.height - 48
            } action: { _, value in
                DispatchQueue.main.async {
                    if nearBottom != value { nearBottom = value }
                }
            }
            .onChange(of: messages.last?.seq) {
                if nearBottom {
                    let arrived = query.isEmpty && messages.last?.client_id == chatHistory.latestArrival
                    withAnimation(arrived ? arrivalAnimation : nil) { scroll.scrollTo(edge: .bottom) }
                }
            }
            .onChange(of: chatHistory.loading) { _, loading in
                guard !loading, let anchor = olderAnchor else { return }
                olderAnchor = nil
                if chatHistory.error == nil, chatHistory.messages.first?.seq != anchor,
                   visibility.ids.contains(anchor) || visibility.ids.isEmpty {
                    scroll.scrollTo(id: anchor, anchor: .top)
                }
            }
            .onChange(of: chatHistory.focusSequence, initial: true) { _, sequence in
                if sequence != nil, chatEnabled, let target = store.takeSearchAnchor(in: chat.id) {
                    scroll.scrollTo(id: target, anchor: .center)
                }
            }
            .onChange(of: pending.last?.id) {
                if let last = pending.last, last.id == chatHistory.latestArrival {
                    withAnimation(arrivalAnimation) { scroll.scrollTo(edge: .bottom) }
                }
            }
            if noMatches {
                WorkspaceStateLabel(title: "Ничего не найдено", symbol: "magnifyingglass")
            } else if messages.isEmpty && pending.isEmpty && !chatHistory.loading && chatHistory.error == nil {
                VStack(spacing: 14) {
                    WorkspaceStateLabel(title: "Сообщений пока нет", symbol: "bubble.left")
                    Button("Написать сообщение") { composing = true }
                        .workspaceGlassButton()
                }
            }
        }
    }

    private func loadEarlier() {
        guard chatEnabled, !chatHistory.loading, chatHistory.error == nil,
              search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let anchor = visibility.ids.min() ?? chatHistory.messages.first?.seq
        if store.loadOlder(in: chat.id) { olderAnchor = anchor }
    }

    private func retryHistory() {
        if chatHistory.before != nil { olderAnchor = visibility.ids.min() }
        store.retryHistory(in: chat.id)
    }

    private func scheduleVisibleRead() {
        guard visibility.readsEnabled, !visibility.readScheduled else { return }
        visibility.readScheduled = true
        // SwiftUI can report visibility during layout. Use the latest IDs once layout exits.
        DispatchQueue.main.async {
            visibility.readScheduled = false
            guard visibility.readsEnabled,
                  let latest = visibility.ids.max(), latest > store.readCursor(chat.id) else { return }
            if let visible = chatHistory.messages.lastVisibleIncoming(in: visibility.ids, excluding: store.user?.id) {
                store.markRead(chat.id, through: visible)
            }
        }
    }

    @ViewBuilder private func scrollWithoutBars<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if #available(macOS 26.0, *) {
            content().scrollEdgeEffectHidden(true)
        } else {
            content()
        }
    }
}

// Tracking visible IDs does not affect the rendered history.
private final class MessageVisibility {
    var ids: Set<Int64> = []
    var readsEnabled = false
    var readScheduled = false
}
