import QuickLookUI
import SwiftUI

struct AttachmentPreview: View {
    let attachment: Message.Attachment
    let store: WorkspaceStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(attachment.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(ByteCountFormatter.string(fromByteCount: attachment.size, countStyle: .file))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                WorkspaceActionBar {
                    Button("Сохранить…", systemImage: "arrow.down.circle") {
                        Task { await store.saveAttachment(attachment) }
                    }
                    .buttonStyle(WorkspaceActionButtonStyle())
                    Button("Закрыть", systemImage: "xmark", action: { dismiss() })
                        .labelStyle(.iconOnly)
                        .buttonStyle(WorkspaceActionButtonStyle(iconOnly: true))
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(12)
            Divider()
            if let url = store.previewURL(attachment) {
                EmbeddedQuickLook(url: url)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = store.previewError {
                VStack(spacing: 12) {
                    WorkspaceStateLabel(title: "Предпросмотр недоступен", symbol: "doc")
                    Text(error).font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Повторить") { store.previewFile(attachment) }
                        .workspaceGlassButton()
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView("Загрузка файла…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 620, idealWidth: 820, minHeight: 440, idealHeight: 620)
    }
}

private struct EmbeddedQuickLook: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        QLPreviewView(frame: .zero, style: .normal)
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        if (view.previewItem as? NSURL) != (url as NSURL) { view.previewItem = url as NSURL }
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) {
        view.close()
    }
}
