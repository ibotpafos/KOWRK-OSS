import SwiftUI

struct ChecklistCard: View {
    let checklist: ChatChecklist
    let key: ChatChecklist.Key
    let store: WorkspaceStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(checklist.title, systemImage: "checklist").font(.headline)
            ForEach(checklist.items.indices, id: \.self) { index in
                let item = checklist.items[index]
                Toggle(isOn: Binding(get: { item.done }, set: {
                    store.setChecklistItem(key, item: index, done: $0)
                })) {
                    Text(item.text).strikethrough(item.done)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("chat-checklist-item-\(index)")
            }
            Text("\(checklist.completed) из \(checklist.items.count) выполнено")
                .font(.caption).foregroundStyle(.secondary)
        }
        .disabled(!store.connected || store.updatingChecklists.contains(key))
        .task(id: store.connected) { store.refreshChecklist(key) }
    }
}

struct ChecklistComposer: View {
    let chatID: String
    let store: WorkspaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var text = ""
    @State private var requestID = UUID().uuidString

    private var submission: ChatChecklist.Submission? {
        store.checklistSubmission.flatMap { $0.id == requestID ? $0 : nil }
    }

    var body: some View {
        let draft = ChatChecklist.Draft(title: title, text: text)
        let sending = submission?.sending == true
        VStack(alignment: .leading, spacing: 12) {
            Text("Новый список задач").font(.title2.bold())
            TextField("Название (необязательно)", text: $title)
                .accessibilityIdentifier("checklist-title")
                .disabled(sending)
            Text("Задачи — по одной на строку (до 20)").foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body)
                .frame(height: 145)
                .accessibilityLabel("Задачи")
                .accessibilityIdentifier("checklist-items")
                .disabled(sending)
            if let error = submission?.error {
                Text(error).foregroundStyle(.red)
            } else if !draft.valid, !draft.items.isEmpty {
                Text("Сократите название или пункты списка.").foregroundStyle(.secondary)
            }
            HStack {
                if sending { ProgressView().controlSize(.small) }
                Spacer()
                WorkspaceActionBar {
                    Button("Отмена") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(sending)
                    Button("Отправить") { store.submitChecklist(draft, in: chatID, requestID: requestID) }
                        .foregroundStyle(WorkspaceTheme.accent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!draft.valid || !store.connected || sending)
                        .accessibilityIdentifier("checklist-send")
                }
                .buttonStyle(WorkspaceActionButtonStyle())
            }
        }
        .padding(20)
        .frame(width: 420)
        .interactiveDismissDisabled(sending)
        .onChange(of: submission) { _, state in
            if state?.sending == false, state?.error == nil { dismiss() }
        }
    }
}
