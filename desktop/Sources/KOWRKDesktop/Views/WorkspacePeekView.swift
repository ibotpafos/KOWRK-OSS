import SwiftUI

@MainActor
@Observable
final class WorkspacePeekPresentation {
    var expanded = false
}

struct WorkspacePeekView: View {
    let store: WorkspaceStore
    let presentation: WorkspacePeekPresentation
    let notch: CGSize?
    let toggle: () -> Void
    let collapse: () -> Void
    let openWorkspace: (String?) -> Void
    @State private var showsGame = false

    private var expanded: Bool { presentation.expanded }

    private var indicator: String {
        if store.incomingCall != nil { return "phone.arrow.down.left" }
        if store.call.conversationID != nil { return "phone.fill" }
        return "bubble.left.fill"
    }

    var body: some View {
        Group {
            if let notch {
                let radius: CGFloat = expanded ? 21 : 12
                let shape = UnevenRoundedRectangle(bottomLeadingRadius: radius, bottomTrailingRadius: radius)
                VStack(spacing: 0) {
                    notchBar(notch)
                    if expanded { expandedContent }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(.black, in: shape)
                .clipShape(shape)
            } else {
                let radius: CGFloat = expanded ? 21 : 12
                let shape = UnevenRoundedRectangle(topLeadingRadius: store.incomingCall == nil ? radius : 0,
                                                   bottomLeadingRadius: radius,
                                                   bottomTrailingRadius: store.incomingCall == nil ? 0 : radius)
                content.background(.black, in: shape).clipShape(shape)
                    .overlay { shape.strokeBorder(.white.opacity(0.13)).allowsHitTesting(false) }
            }
        }
        .environment(\.colorScheme, .dark)
        .tint(WorkspaceTheme.accent)
        .onChange(of: expanded) { _, expanded in
            if !expanded { showsGame = false }
        }
    }

    @ViewBuilder private var expandedContent: some View {
        if let id = store.incomingCall {
            incomingControls(id)
        } else if showsGame {
            WorkspaceDockingGame { showsGame = false }
        } else {
            preview
        }
    }

    private var content: some View {
        Group {
            if expanded { expandedContent } else { edgeTab }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func notchBar(_ notch: CGSize) -> some View {
        Button(action: expanded ? collapse : toggle) {
            HStack(spacing: 0) {
                Image(systemName: indicator)
                    .foregroundStyle(WorkspaceTheme.accent)
                    .frame(maxWidth: .infinity)
                Color.clear.frame(width: notch.width)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
            .frame(height: notch.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(expanded ? "Свернуть предпросмотр" : "Открыть предпросмотр KOWRK")
        .accessibilityValue(store.incomingCall != nil ? "Входящий звонок" : "")
        .help(expanded ? "Свернуть предпросмотр · Esc" : "Открыть предпросмотр KOWRK")
    }

    private var edgeTab: some View {
        Button(action: toggle) {
            HStack(spacing: 7) {
                Image(systemName: indicator)
                    .foregroundStyle(WorkspaceTheme.accent)
                    .accessibilityHidden(true)
                Text("KOWRK").fontWeight(.semibold)
                Image(systemName: "chevron.left")
                    .font(.system(size: 7, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .font(.system(size: 11))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Открыть предпросмотр KOWRK")
        .accessibilityValue(store.incomingCall != nil ? "Входящий звонок" : "")
    }

    private func incomingControls(_ id: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                WorkspaceAvatar(name: store.incomingCallName, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.incomingEncrypted ? "Защищённый звонок" : "Входящий звонок")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(store.incomingCallName).font(.headline).lineLimit(1)
                }
                Spacer()
                if notch == nil {
                    Button("Свернуть", systemImage: "chevron.up", action: collapse)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                }
            }
            HStack(spacing: 22) {
                callAction("Отклонить", icon: "phone.down.fill", color: .red, action: store.declineIncomingCall)
                callAction("С видео", icon: "video.fill", color: .blue) { answer(id, video: true) }
                callAction("Ответить", icon: "phone.fill", color: .green) { answer(id, video: false) }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func callAction(_ title: String, icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(color, in: Circle())
                Text(title).font(.caption)
                    .foregroundStyle(.white)
            }
            .frame(width: 75)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(title)
    }

    private func answer(_ id: String, video: Bool) {
        store.answerIncomingCall(video: video)
        if store.call.conversationID == id || store.protectedCallPrompt?.conversation == id { openWorkspace(id) }
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("KOWRK", systemImage: indicator)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 3) { showsGame = true }
                Spacer()
                if notch == nil {
                    Button("Свернуть предпросмотр", systemImage: "chevron.up", action: collapse)
                        .labelStyle(.iconOnly)
                        .help("Свернуть предпросмотр · Esc")
                }
            }
            if let active = store.call.conversationID {
                VStack(alignment: .leading, spacing: 5) {
                    Button("Вернуться к звонку", systemImage: "phone.fill") {
                        store.call.showsStage = true
                        openWorkspace(active)
                    }
                    .foregroundStyle(WorkspaceTheme.online)
                    if let room = store.call.room {
                        WorkspaceCallStatus(room: room, call: store.call)
                    } else {
                        Text("Подключение…").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            ScrollView {
                previewChats
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button("Открыть KOWRK", systemImage: "arrow.up.right") {
                store.call.showsStage = false
                openWorkspace(nil)
            }
                .buttonStyle(.bordered)
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .buttonStyle(.plain)
        .padding(14)
    }

    private var previewChats: some View {
        VStack(alignment: .leading, spacing: 6) {
            if store.user == nil {
                Text("Войдите через gdmuz.com в окне KOWRK").foregroundStyle(.secondary)
            } else if store.conversations.isEmpty {
                Text("Диалогов пока нет").foregroundStyle(.secondary)
            } else {
                ForEach(store.conversations.prefix(3)) { chat in
                    Button {
                        store.call.showsStage = false
                        openWorkspace(chat.id)
                    } label: {
                        HStack(spacing: 8) {
                            WorkspaceAvatar(name: chat.title, team: chat.isTeam, size: 27)
                                .overlay(alignment: .topTrailing) {
                                    if chat.unreadCount > 0 {
                                        UnreadBadge(count: chat.unreadCount).offset(x: 4, y: -4)
                                    }
                                }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(chat.title).font(.callout.weight(.semibold)).lineLimit(1)
                                Text(chat.call_active ? "Идёт звонок" : store.lastMessage(chat.id)?.preview ?? "Переписка")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        .padding(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                }
            }
        }
    }
}
