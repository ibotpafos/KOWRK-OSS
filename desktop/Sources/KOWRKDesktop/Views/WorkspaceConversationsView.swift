import SwiftUI

struct WorkspaceConversationsView: View {
    let store: WorkspaceStore

    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @State private var choosingPerson = false

    var body: some View {
        HSplitView {
            ConversationSidebar(store: store, search: $search, searchFocused: $searchFocused) { choosingPerson = true }
                .frame(minWidth: 290, maxWidth: 380, maxHeight: .infinity)
                .ignoresSafeArea(.container, edges: .top)
                .anchorPreference(key: ChatPaneBounds.self, value: .bounds) { [.sidebar: $0] }
            conversationPane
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

    private var conversationPane: some View {
        let chat = store.activeChat
        let showsProfile = store.showsProfile
        return ZStack {
            Group {
                if let chat {
                    ConversationView(chat: chat, store: store).id(chat.id)
                } else {
                    WorkspaceStateLabel(title: "Выберите диалог", symbol: "bubble.left.and.bubble.right")
                }
            }
            .coveredByWorkspaceOverlay(showsProfile)
            if showsProfile, let user = store.user {
                let contact = store.profile == .contact ? chat : nil
                WorkspaceProfileView(store: store, name: contact?.title ?? user.name, contact: contact)
            }
        }
    }
}

private struct ChatPaneBounds: PreferenceKey {
    enum Pane { case sidebar, conversation }
    static let defaultValue: [Pane: Anchor<CGRect>] = [:]

    static func reduce(value: inout [Pane: Anchor<CGRect>], nextValue: () -> [Pane: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}
