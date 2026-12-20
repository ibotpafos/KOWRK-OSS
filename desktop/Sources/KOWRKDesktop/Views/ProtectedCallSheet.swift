import SwiftUI

struct ProtectedCallSheet: View {
    let incoming: Bool
    let returning: Bool
    let confirm: (CallEncryptionKey) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var generated = ""

    var body: some View {
        let key = CallEncryptionKey(code)
        VStack(alignment: .leading, spacing: 12) {
            Label("Защищённый звонок", systemImage: "lock.shield").font(.headline)
            Text(returning
                 ? "Введите тот же общий код K1-… и оставьте Safari на iPhone открытым до завершения переноса."
                 : incoming
                 ? "Введите код, полученный от собеседника по отдельному защищённому каналу."
                 : "Сгенерируйте код и передайте его собеседнику по отдельному защищённому каналу до звонка. Не отправляйте его в чат Коврика.")
                .foregroundStyle(.secondary)
            SecureField("Общий код K1-…", text: $code)
                .accessibilityIdentifier("protected-call-code")
            if !incoming && !returning {
                Button("Сгенерировать код") {
                    generated = CallEncryptionKey.generateCode()
                    code = generated
                }
                .workspaceGlassButton()
                if !generated.isEmpty, generated == code {
                    Text(generated).font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .accessibilityIdentifier("protected-call-generated")
                }
            }
            WorkspaceActionBar {
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(returning ? "Продолжить" : incoming ? "Ответить" : "Позвонить") {
                    if let key { confirm(key) }
                }
                .foregroundStyle(WorkspaceTheme.accent)
                .keyboardShortcut(.defaultAction)
                .disabled(key == nil)
            }
            .buttonStyle(WorkspaceActionButtonStyle())
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(20)
        .frame(width: 460)
    }
}
