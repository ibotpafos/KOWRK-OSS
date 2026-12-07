import SwiftUI

struct NewConversationView: View {
    let people: [Person]
    let select: (Person) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @FocusState private var searching: Bool

    private var matches: [Person] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return people.filter { query.isEmpty || $0.name.localizedStandardContains(query) }
    }

    var body: some View {
        let results = matches
        VStack(alignment: .leading, spacing: 12) {
            Text("Новый чат")
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            TextField("Имя коллеги", text: $search)
                .textFieldStyle(.plain)
                .padding(.horizontal, 14)
                .frame(height: 44)
                .workspaceGlass(in: Capsule(), interactive: true)
                .focused($searching)
                .disabled(people.isEmpty)
                .onSubmit {
                    if results.count == 1, let person = results.first { open(person) }
                }

            List(results) { person in
                Button {
                    open(person)
                } label: {
                    HStack(spacing: 9) {
                        WorkspaceAvatar(name: person.name, size: 28)
                        Text(person.name)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .overlay {
                if results.isEmpty {
                    WorkspaceStateLabel(
                        title: people.isEmpty ? "Коллег пока нет" : "Никого не найдено",
                        symbol: people.isEmpty ? "person.2" : "magnifyingglass"
                    )
                }
            }
            .frame(height: 220)
            .workspacePanel(radius: WorkspaceTheme.chatPanelRadius)

            Button("Отмена", action: { dismiss() })
                .workspaceGlassButton()
                .keyboardShortcut(.cancelAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(20)
        .frame(width: 400)
        .background(WorkspaceTheme.background)
        .defaultFocus($searching, true)
    }

    private func open(_ person: Person) {
        select(person)
        dismiss()
    }
}
