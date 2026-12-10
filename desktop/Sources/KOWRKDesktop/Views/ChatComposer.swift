import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ChatComposer: View {
    let chatID: String
    let store: WorkspaceStore
    @FocusState.Binding var composing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sendWithEnter") private var sendWithEnter = true
    @State private var choosingFile = false
    @State private var creatingChecklist = false
    @State private var showsEmoji = false
    @State private var dropTargeted = false
    @State private var voice = VoiceRecorder()
    @State private var preview = VoicePlayback()
    @State private var recordingRequest: Task<Void, Never>?
    @State private var selection: TextSelection?

    private var attachments: [AttachmentDraft] { store.attachments[chatID] ?? [] }
    private var draft: String { store.draft(in: chatID) }
    private var hasDraft: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var uploading: Bool { attachments.first?.bytes != nil }
    private var canSendAttachment: Bool { !attachments.isEmpty && !uploading }
    private var outline: RoundedRectangle { RoundedRectangle(cornerRadius: WorkspaceTheme.chatPanelRadius) }
    private static let emoji = ["😀", "😂", "😊", "😍", "🤔", "😎", "🥳", "😅",
                                "🙃", "😢", "😭", "😮", "😴", "😬", "🤯", "🙈",
                                "👍", "👎", "🙌", "👏", "🙏", "🤝", "💪", "✌️",
                                "❤️", "🔥", "✨", "🎉", "💯", "✅", "👀", "🚀"]

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !attachments.isEmpty {
                attachmentList
                    .padding(5)
                    .workspaceGlass(in: outline)
                    .transition(.opacity.combined(with: .offset(y: 4)))
            }
            if let reply = store.reply[chatID] {
                replyRow(reply)
                    .transition(.opacity.combined(with: .offset(y: 4)))
            }
            HStack(alignment: .bottom, spacing: 8) {
                if let started = voice.startedAt {
                    icon("Отменить запись", symbol: "xmark") { voice.cancel(); composing = true }
                        .keyboardShortcut(.cancelAction)
                    RecordingWaveform(recorder: voice)
                    TimelineView(.periodic(from: started, by: 1)) { time in
                        let seconds = max(0, Int(time.date.timeIntervalSince(started)))
                        Label(String(format: "%d:%02d", seconds / 60, seconds % 60), systemImage: "record.circle")
                            .monospacedDigit()
                            .foregroundStyle(.red)
                            .frame(minHeight: 36)
                            .padding(.horizontal, 6)
                            .accessibilityLabel("Запись, \(seconds) сек.")
                    }
                    icon("Завершить запись", symbol: "stop.fill", emphasized: true, action: finishRecording)
                } else {
                    icon("Прикрепить файл", symbol: "paperclip") { choosingFile = true }
                        .disabled(uploading || voice.requesting)
                        .padding(4)
                        .workspaceGlass(in: Circle(), interactive: true)
                    entry
                    let sending = canSendAttachment || hasDraft
                    icon(sending ? "Отправить" : "Записать голосовое сообщение",
                         symbol: sending ? "arrow.up" : "mic", emphasized: sending,
                         action: sending ? send : startRecording)
                        .disabled(sending ? (!canSendAttachment && !store.canSend(in: chatID)) :
                            (recordingRequest != nil || !attachments.isEmpty))
                        .keyboardShortcut(sending ? KeyboardShortcut(.return, modifiers: .command) : nil)
                        .help(sending ? (sendWithEnter ? "Отправить · ↩. Новая строка · ⇧↩" : "Отправить · ⌘↩") :
                            "Записать голосовое сообщение")
                        .padding(4)
                        .workspaceGlass(in: Circle(), interactive: true)
                }
            }
            .padding(voice.startedAt == nil ? 0 : 4)
            .background {
                if voice.startedAt != nil { outline.fill(.regularMaterial) }
            }
        }
        .workspaceGlassGroup()
        .overlay {
            if dropTargeted {
                outline.strokeBorder(WorkspaceTheme.accent, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            attachFiles(urls)
        } isTargeted: { dropTargeted = $0 }
        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: attachments.isEmpty)
        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: store.reply[chatID]?.id)
        .padding(.horizontal, WorkspaceTheme.chatInset)
        .padding(.vertical, WorkspaceTheme.chatInset)
        .frame(maxWidth: .infinity)
        .sheet(isPresented: $creatingChecklist) {
            ChecklistComposer(chatID: chatID, store: store)
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                attachFiles(urls)
            case .failure(let error):
                store.notice = error.localizedDescription
            }
        }
        .onDisappear {
            recordingRequest?.cancel()
            voice.cancel()
            preview.stop()
        }
    }

    private var entry: some View {
        HStack(alignment: .bottom, spacing: 3) {
            icon("Список задач", symbol: "checklist") { creatingChecklist = true }
                .accessibilityIdentifier("chat-checklist-create")
                .disabled(!store.connected)
            TextField("Сообщение", text: Binding(get: { draft }, set: { store.setDraft($0, in: chatID) }),
                      selection: $selection, axis: .vertical)
                .lineLimit(1...5)
                .textFieldStyle(.plain)
                .accessibilityIdentifier("chat-composer-field")
                .padding(.vertical, 8)
                .frame(minHeight: 36)
                .focused($composing)
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers == .shift || (!sendWithEnter && press.modifiers.isEmpty) {
                        insertText("\n")
                        return .handled
                    }
                    guard press.modifiers.isEmpty, canSendAttachment || store.canSend(in: chatID) else { return .ignored }
                    send()
                    return .handled
                }
            icon("Эмодзи", symbol: "face.smiling") { showsEmoji.toggle() }
                .popover(isPresented: $showsEmoji, arrowEdge: .bottom) {
                    VStack(alignment: .trailing, spacing: 8) {
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(34), spacing: 2), count: 8), spacing: 2) {
                            ForEach(Self.emoji, id: \.self) { emoji in
                                Button {
                                    showsEmoji = false
                                    insertText(emoji)
                                    composing = true
                                } label: {
                                    Text(emoji).font(.system(size: 23)).frame(width: 34, height: 34)
                                }
                                .buttonStyle(.borderless)
                                .help(emoji)
                            }
                        }
                        Button("Все эмодзи…") {
                            showsEmoji = false
                            composing = true
                            DispatchQueue.main.async { NSApp.orderFrontCharacterPalette(nil) }
                        }
                    }
                    .padding(10)
                }
        }
        .padding(4)
        .workspaceGlass(in: outline)
    }

    @discardableResult
    private func attachFiles(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty, urls.allSatisfy({ $0.isFileURL && !$0.hasDirectoryPath }) else {
            store.notice = "Прикрепите файлы: папки не поддерживаются"
            return false
        }
        guard store.selected == chatID, voice.startedAt == nil, !voice.requesting,
              !uploading else { return false }
        preview.stop()
        store.attach(urls.map { ComposerAttachment(url: $0, voice: false) }, to: chatID)
        composing = true
        return true
    }

    private func replyRow(_ message: Message) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrowshape.turn.up.left")
                .foregroundStyle(WorkspaceTheme.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text(message.sender.name).font(.caption.weight(.semibold))
                Text(message.preview).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            icon("Отменить ответ", symbol: "xmark") { store.cancelReply() }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .workspaceGlass(in: outline)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var attachmentList: some View {
        if attachments.count > 1 {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(attachments) { draft in
                        attachmentRow(draft).frame(width: 230)
                    }
                }
            }
        } else if let draft = attachments.first {
            attachmentRow(draft)
        }
    }

    private func attachmentRow(_ draft: AttachmentDraft) -> some View {
        HStack(spacing: 8) {
            if draft.file.kind == "voice" && draft.bytes == nil {
                let playing = preview.playing != nil
                icon(playing ? "Остановить прослушивание" : "Прослушать запись", symbol: playing ? "stop.fill" : "play.fill") {
                    if playing { preview.stop() }
                    else {
                        do { try preview.play(draft.file.url, id: "preview") }
                        catch { store.notice = error.localizedDescription }
                    }
                }
            } else {
                Image(systemName: draft.file.kind == "voice" ? "waveform" : "doc")
                    .frame(width: 36)
            }
            VStack(alignment: .leading) {
                if let waveform = draft.file.waveform {
                    PlaybackWaveform(waveform: waveform, playback: preview, playing: preview.playing != nil)
                        .frame(maxWidth: 200)
                    Text(waveform.durationLabel)
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityLabel("Длительность \(waveform.durationLabel)")
                } else {
                    Text(draft.file.label).lineLimit(1).truncationMode(.middle)
                }
                if let bytes = draft.bytes {
                    Text(bytes == 0 ? "Загрузка…" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                        .font(.caption).foregroundStyle(.secondary)
                } else if let error = draft.error {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
            Spacer(minLength: 0)
            if draft.bytes != nil { ProgressView().controlSize(.small).padding(.trailing, 10) }
            else {
                icon("Убрать вложение: \(draft.file.label)", symbol: "xmark") {
                    preview.stop()
                    store.removeAttachment(draft.id, in: chatID)
                }
                .disabled(uploading)
            }
        }
    }

    private func icon(_ title: String, symbol: String, emphasized: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: emphasized ? .semibold : .medium))
                .foregroundStyle(emphasized ? WorkspaceTheme.accentInk : Color.primary)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .frame(width: 36, height: 36)
                .background {
                    Circle().fill(WorkspaceTheme.action).opacity(emphasized ? 1 : 0)
                }
                .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: symbol)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(title)
    }

    private func send() {
        preview.stop()
        if canSendAttachment { store.sendAttachments(in: chatID) }
        else {
            if let reply = store.reply[chatID] {
                store.setDraft("\u{21AA} \(reply.sender.name): \(reply.preview)\n\(draft)", in: chatID)
            }
            store.sendDraft(in: chatID)
            store.cancelReply()
        }
    }

    private func insertText(_ insertion: String) {
        var text = draft
        var range = text.endIndex..<text.endIndex
        if case .selection(let current)? = selection?.indices,
           (current.lowerBound == text.endIndex || text.indices.contains(current.lowerBound)),
           (current.upperBound == text.endIndex || text.indices.contains(current.upperBound)) {
            range = current
        }
        let offset = range.lowerBound.utf16Offset(in: text)
        text.replaceSubrange(range, with: insertion)
        store.setDraft(text, in: chatID)
        selection = TextSelection(insertionPoint: String.Index(utf16Offset: offset + insertion.utf16.count, in: text))
    }

    private func startRecording() {
        guard recordingRequest == nil else { return }
        composing = false
        recordingRequest = Task {
            defer { recordingRequest = nil }
            do {
                try await voice.start { [store, chatID] recording in
                    store.attach([recording], to: chatID)
                }
            } catch is CancellationError {
                return
            } catch {
                store.notice = error.localizedDescription
            }
        }
    }

    private func finishRecording() {
        if let recording = voice.finish() {
            store.attach([recording], to: chatID)
        }
        composing = true
    }
}
