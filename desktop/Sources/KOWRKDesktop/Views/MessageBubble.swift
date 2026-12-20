import SwiftUI

struct MessageBubble: View {
    let message: Message
    let store: WorkspaceStore
    let own: Bool
    let showReceipt: Bool
    let showAuthor: Bool
    let grouped: Bool

    var body: some View {
        let bubbleContent = content
        ChatBubble(own: own, grouped: grouped) {
            if showAuthor {
                Text(message.sender.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WorkspaceTheme.accent)
                    .lineLimit(1)
            }
            if let checklist = message.checklist {
                ChecklistCard(checklist: checklist, key: .init(conversation: message.conversation_id, seq: message.seq), store: store)
                timestamp
            } else if message.kind == "voice", let attachment = message.attachment, let waveform = attachment.waveform {
                HStack(alignment: .bottom, spacing: 10) {
                    voiceNote(attachment, waveform: waveform)
                    timestamp
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .lastTextBaseline, spacing: 10) {
                        bubbleContent.fixedSize(horizontal: true, vertical: false)
                        timestamp
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        bubbleContent
                        timestamp
                    }
                }
            }
            if message.kind == "voice", let attachment = message.attachment {
                transcription(attachment)
            }
        }
        .contextMenu {
            Button("Ответить", systemImage: "arrowshape.turn.up.left") { store.startReply(message) }
            if let text = message.text {
                Button("Скопировать текст", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            }
            if let attachment = message.attachment, attachment.kind == "voice" {
                Menu("Язык расшифровки", systemImage: "globe") {
                    ForEach(TranscriptLanguage.spoken, id: \.self) { language in
                        Button(language.title) { store.transcribeVoice(attachment, language: language) }
                    }
                }
                .disabled(store.transcribingVoice != nil)
            }
            if let attachment = message.attachment, attachment.kind == "file" {
                Button("Предпросмотр", systemImage: "eye") { store.previewFile(attachment) }
                Button("Сохранить…", systemImage: "arrow.down.circle") { Task { await store.saveAttachment(attachment) } }
            }
        }
    }

    private func transcription(_ attachment: Message.Attachment) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let text = store.transcripts[attachment.id] {
                Text(text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = store.transcriptErrors[attachment.id] {
                Text(error).foregroundStyle(.secondary).font(.caption)
            }
            if store.transcribingVoice == attachment.id {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Распознаём речь…").font(.caption)
                }
            } else {
                Button(store.transcripts[attachment.id] == nil ? "Расшифровать" : "Распознать ещё раз",
                       systemImage: "text.bubble") { store.transcribeVoice(attachment) }
                .buttonStyle(.borderless)
                .fixedSize()
                .disabled(store.transcribingVoice != nil)
            }
        }
        .frame(maxWidth: 320, alignment: .leading)
    }

    private func voiceNote(_ attachment: Message.Attachment, waveform: VoiceWaveform) -> some View {
        let playing = store.playback.playing == attachment.id
        let loading = store.loadingVoice == attachment.id
        let action = playing ? "Остановить воспроизведение" : "Воспроизвести голосовое"
        return HStack(spacing: 10) {
            Button {
                store.toggleVoice(attachment)
            } label: {
                Group {
                    if loading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: playing ? "stop.circle.fill" : "play.circle.fill")
                            .font(.system(size: 29))
                            .foregroundStyle(WorkspaceTheme.accent)
                    }
                }
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(loading ? "Отменить загрузку голосового" : action)
            .help(action)
            VStack(alignment: .leading, spacing: 3) {
                PlaybackWaveform(waveform: waveform, playback: store.playback, playing: playing)
                    .frame(width: CGFloat(min(156, max(56, waveform.samples.count * 4))))
                Text(waveform.durationLabel).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityLabel("Длительность \(waveform.durationLabel)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Голосовое сообщение")
    }

    @ViewBuilder private var content: some View {
        if let link = message.callLink {
            Button("Подключиться к звонку", systemImage: "phone.arrow.up.right") {
                store.openCallLink(link)
            }
            .buttonStyle(.borderless)
            .contextMenu {
                Button("Скопировать ссылку") { store.copyCallLink(link) }
            }
        } else if let text = message.text {
            Text(MessageLinks.attributed(text))
                .textSelection(.enabled)
                .environment(\.openURL, OpenURLAction { url in
                    if let conversation = CallLink.conversation(in: url) {
                        store.openCallLink(conversation)
                        return .handled
                    }
                    return MessageLinks.isWeb(url) ? .systemAction : .discarded
                })
        } else if let attachment = message.attachment, attachment.usesInlinePreview,
                  !store.failedImages.contains(attachment.id) {
            if let picture = store.images[attachment.id] {
                Button { store.previewFile(attachment) } label: {
                    Image(nsImage: picture)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: 320, maxHeight: 320)
                        .clipShape(RoundedRectangle(cornerRadius: WorkspaceTheme.radius))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Открыть изображение \(attachment.name)")
            } else {
                ProgressView().controlSize(.small)
                    .onAppear { store.previewImage(attachment) }
            }
        } else if let attachment = message.attachment {
            if message.kind == "voice" {
                let playing = store.playback.playing == attachment.id
                let loading = store.loadingVoice == attachment.id
                Button {
                    store.toggleVoice(attachment)
                } label: {
                    if loading {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Голосовое сообщение")
                        }
                    } else {
                        Label("Голосовое сообщение", systemImage: playing ? "stop.circle.fill" : "play.circle.fill")
                    }
                }
                .buttonStyle(.plain)
                .help(playing ? "Остановить воспроизведение" : "Воспроизвести голосовое")
            } else {
                HStack(spacing: 8) {
                    Button { store.previewFile(attachment) } label: {
                        HStack(spacing: 9) {
                            Image(systemName: "doc.fill")
                                .font(.title2)
                                .foregroundStyle(WorkspaceTheme.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(attachment.name).lineLimit(1).truncationMode(.middle)
                                Text(ByteCountFormatter.string(fromByteCount: attachment.size, countStyle: .file))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: 220, alignment: .leading)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Открыть \(attachment.name)")
                    .help("Открыть внутри Коврика")
                    Button("Сохранить…", systemImage: "arrow.down.circle") {
                        Task { await store.saveAttachment(attachment) }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .help("Сохранить файл")
                }
            }
        } else {
            Label(message.preview, systemImage: message.kind == "voice" ? "waveform" : "doc")
        }
    }

    private var timestamp: some View {
        HStack(spacing: 4) {
            Text(message.date, style: .time)
            if showReceipt {
                let read = store.peerReads[message.conversation_id, default: 0] >= message.seq
                Image(systemName: read ? "checkmark.circle.fill" : "checkmark")
                    .foregroundStyle(read ? WorkspaceTheme.accent : Color.secondary)
                    .accessibilityLabel(read ? "Прочитано" : "Отправлено")
                    .help(read ? "Прочитано" : "Отправлено")
            }
        }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize()
    }
}

struct ChatBubble<Content: View>: View {
    let own: Bool
    var grouped = false
    @ViewBuilder let content: () -> Content
    private let corner: CGFloat = 18
    private var outline: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: grouped && !own ? 8 : corner,
            bottomLeadingRadius: own ? corner : 8,
            bottomTrailingRadius: own ? 8 : corner,
            topTrailingRadius: grouped && own ? 8 : corner
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4, content: content)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background {
                outline.fill(own ? WorkspaceTheme.outgoing : WorkspaceTheme.surface)
                    .overlay { outline.strokeBorder(WorkspaceTheme.hairline) }
            }
            .frame(maxWidth: 500, alignment: own ? .trailing : .leading)
            .frame(maxWidth: .infinity, alignment: own ? .trailing : .leading)
    }
}
