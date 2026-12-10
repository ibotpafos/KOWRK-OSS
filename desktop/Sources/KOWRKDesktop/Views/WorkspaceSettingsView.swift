import AppKit
import SwiftUI

enum WorkspaceAppearance: String, CaseIterable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: "Системная"
        case .light: "Светлая"
        case .dark: "Тёмная"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

struct WorkspaceSettingsView: View {
    private enum Category: String, CaseIterable {
        case general = "Основные"
        case calls = "Звонки"
        case members = "Участники"
        case diagnostics = "Диагностика"
        case account = "Аккаунт"

        var icon: String {
            switch self {
            case .general: "slider.horizontal.3"
            case .calls: "phone"
            case .members: "person.2"
            case .diagnostics: "stethoscope"
            case .account: "person.crop.circle"
            }
        }
    }

    let store: WorkspaceStore
    @Binding var appearance: WorkspaceAppearance
    @Bindable var sounds: WorkspaceCallSounds
    @AppStorage("sendWithEnter") private var sendWithEnter = true
    @AppStorage(ChatNotification.soundsKey) private var chatSoundsEnabled = true
    @AppStorage("screenShare60FPS") private var screenShare60FPS = false
    @AppStorage(WorkspaceCallNotes.automaticKey) private var automaticCallNotes = false
    @State private var invite = ""
    @State private var category = Category.general

    var body: some View {
        HStack(spacing: 0) {
            settingsSidebar
            Divider()
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Button("Назад", systemImage: "chevron.left") { store.showsSettings = false }
                        .disabled(store.signingOut)
                        .keyboardShortcut(.cancelAction)
                        .help("Назад · Esc")
                        .workspaceGlassIconButton()
                    Text(category.rawValue)
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("settings-section-title")
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)

                settingsForm
                    .id(category)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(category.rawValue)
            }
            .frame(maxWidth: 720, maxHeight: .infinity)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: store.user?.id) { store.loadMembers() }
    }

    private var settingsSidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                Text("Настройки")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                ForEach(Category.allCases, id: \.self) { item in
                    if item == .members {
                        Divider().padding(.vertical, 6)
                    }
                    Button {
                        category = item
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: item.icon)
                                .font(.system(size: 13, weight: .medium))
                                .frame(width: 26, height: 26)
                                .foregroundStyle(WorkspaceTheme.accent)
                                .background(WorkspaceTheme.accent.opacity(0.13), in: .rect(cornerRadius: 7))
                                .accessibilityHidden(true)
                            Text(item.rawValue)
                                .font(.callout.weight(category == item ? .semibold : .regular))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 44)
                        .background(category == item ? WorkspaceTheme.selected : .clear, in: .rect(cornerRadius: WorkspaceTheme.radius))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(category == item ? .isSelected : [])
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 22)
        }
        .frame(width: 216)
        .frame(maxHeight: .infinity)
        .background(WorkspaceTheme.sidebar)
        .accessibilityElement(children: .contain)
    }

    private var settingsForm: some View {
        Form {
            switch category {
            case .general:
                Section("Внешний вид") {
                    Picker("Оформление", selection: $appearance) {
                        ForEach(WorkspaceAppearance.allCases, id: \.self) { option in
                            Text(option.title).tag(option)
                        }
                    }
                }
                Section("Сообщения") {
                    Toggle("Отправлять по Enter", isOn: $sendWithEnter)
                        .help("Если выключено, Enter переносит строку, а ⌘Enter отправляет сообщение")
                    Toggle("Звуки сообщений", isOn: $chatSoundsEnabled)
                }
            case .calls:
                callSettings
            case .members:
                members
            case .diagnostics:
                DiagnosticsSettings(store: store)
            case .account:
                Section("Рабочая площадка") {
                    if let user = store.user {
                        LabeledContent("Вы вошли как", value: user.name)
                        Button("Выйти из аккаунта", role: .destructive, action: store.signOut)
                            .workspaceGlassButton()
                            .disabled(store.signingOut)
                    } else {
                        Text("Войдите в рабочую площадку, чтобы управлять аккаунтом.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder private var callSettings: some View {
        Section("Сигналы") {
            Toggle("Звук входящего и исходящего вызова", isOn: $sounds.ringEnabled)
            Toggle("Звуки подключения и завершения", isOn: $sounds.effectsEnabled)
            Slider(value: $sounds.volume, in: 0...1, step: 0.05) {
                Text("Громкость сигналов")
            }
            .accessibilityValue(sounds.volume.formatted(.percent))
            .help("Громкость собеседника можно настроить ниже")
            Menu("Прослушать сигнал", systemImage: "speaker.wave.2") {
                ForEach(WorkspaceCallSounds.Cue.allCases) { cue in
                    Button(cue.title) { sounds.preview(cue) }
                }
            }
            .disabled(sounds.volume == 0)
        }
        Section("Устройства и микрофон") {
            CallAudioControls(call: store.call)
        }
        Section("Демонстрация экрана") {
            Toggle("Показывать экран с частотой до 60 кадр/с", isOn: $screenShare60FPS)
                .help("Применяется при следующем показе экрана. По умолчанию до 30 кадр/с.")
        }
        Section("Запись и итоги звонков") {
            Toggle("Автоматически записывать рабочие звонки", isOn: $automaticCallNotes)
            Text("Включайте, только если все участники согласны на запись. Индикатор виден только на этом Mac. Применяется со следующего звонка.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Открыть папку локальных записей") {
                let root = CallNotesCapture.defaultRoot
                do {
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])
                    NSWorkspace.shared.open(root)
                } catch {
                    store.notice = "Не удалось открыть папку локальных записей."
                }
            }
            .workspaceGlassButton()
        }
    }

    @ViewBuilder private var members: some View {
        if store.membersAllowed {
            Section("Доступ к рабочей площадке") {
                HStack(spacing: 8) {
                    TextField("email@example.com", text: $invite)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { store.invite(invite); invite = "" }
                    Button("Пригласить") {
                        store.invite(invite)
                        invite = ""
                    }
                    .workspaceGlassButton()
                    .disabled(invite.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                ForEach(store.members) { member in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(member.name).lineLimit(1)
                            Text(member.email).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if !member.enabled {
                            Text("Закрыт").font(.caption).foregroundStyle(.secondary)
                        }
                        Button("Закрыть доступ", role: .destructive) { store.revoke(member.email) }
                            .disabled(!member.enabled)
                            .help("Закрыть доступ к рабочей площадке")
                    }
                }
                if let error = store.membersError {
                    Text(error).font(.caption).foregroundStyle(.red)
                    Button("Повторить", action: store.loadMembers)
                }
            }
        } else if store.membersBusy {
            ProgressView("Загружаем участников…").controlSize(.small)
        } else if let error = store.membersError {
            Text(error).foregroundStyle(.secondary)
            Button("Повторить", action: store.loadMembers)
        } else if store.user == nil {
            Text("Войдите в рабочую площадку, чтобы управлять участниками.")
                .foregroundStyle(.secondary)
        } else {
            Text("Приглашать участников может владелец рабочей площадки.")
                .foregroundStyle(.secondary)
        }
    }
}
