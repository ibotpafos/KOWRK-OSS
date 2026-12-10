import SwiftUI

struct WorkspaceProfileView: View {
    let store: WorkspaceStore
    let name: String
    let contact: Conversation?

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 12) {
                    WorkspaceAvatar(name: name, size: 104)
                    Text(name)
                        .font(.title.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("workspace-profile-name")
                    if let contact {
                        ChatPresenceLabel(chat: contact, presence: store.presence(for: contact))
                    } else {
                        Text(store.connected ? "На связи" : "Подключение…")
                            .foregroundStyle(store.connected ? WorkspaceTheme.online : .secondary)
                    }
                }
                if let contact {
                    let muted = store.isMuted(contact.id)
                    HStack(alignment: .top, spacing: 12) {
                        Group {
                            action("Звонок", label: "Позвонить", symbol: "phone.fill") {
                                store.profile = nil
                                store.placeCall(contact.id)
                            }
                            action("Видео", label: "Видеозвонок", symbol: "video.fill") {
                                store.profile = nil
                                store.placeCall(contact.id, video: true)
                            }
                        }
                        .disabled(!store.canPlaceCall)
                        action("Уведомления", label: muted ? "Включить уведомления" : "Отключить уведомления",
                               symbol: muted ? "bell.slash.fill" : "bell.fill") { store.toggleMute(contact.id) }
                    }
                    .workspaceGlassGroup()
                } else {
                    Button("Настройки", systemImage: "gearshape") { store.showsSettings = true }
                        .controlSize(.large)
                        .tint(.clear)
                        .workspaceGlassButton()
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Вход через").font(.caption).foregroundStyle(.secondary)
                        Text("gdmuz.com")
                    }
                    .frame(maxWidth: 380, alignment: .leading)
                    .padding(16)
                    .workspacePanel(radius: WorkspaceTheme.chatPanelRadius)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, WorkspaceTheme.inset)
            .padding(.top, 52)
            .padding(.bottom, 24)
        }
        .overlay(alignment: .topLeading) {
            glassButton("Назад к чатам", symbol: "chevron.left") { store.profile = nil }
                .keyboardShortcut(.cancelAction)
                .help("Назад к чатам")
                .padding(10)
        }
    }

    private func action(_ title: String, label: String, symbol: String, perform: @escaping () -> Void) -> some View {
        VStack(spacing: 6) {
            glassButton(label, symbol: symbol, diameter: 54, perform: perform)
                .help(label)
            Text(title).font(.caption).accessibilityHidden(true)
        }
        .frame(minWidth: 68)
    }

    private func glassButton(_ label: String, symbol: String, diameter: CGFloat = 44,
                             perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol)
                .font(.system(size: diameter == 54 ? 22 : 17, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 24, height: 24)
        }
        .accessibilityLabel(label)
        .workspaceGlassIconButton(diameter: diameter)
    }
}
