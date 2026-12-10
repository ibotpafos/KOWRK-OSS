import Foundation

final class ComposerAttachment {
    let url: URL
    let kind: String
    let waveform: VoiceWaveform?
    private let scoped: Bool

    init(url: URL, voice: Bool, waveform: VoiceWaveform? = nil) {
        self.url = url
        kind = voice ? "voice" : "file"
        self.waveform = waveform
        scoped = !voice && url.startAccessingSecurityScopedResource()
    }

    var label: String {
        kind == "voice" ? "Голосовое сообщение" : url.lastPathComponent
    }

    deinit {
        if scoped { url.stopAccessingSecurityScopedResource() }
        if kind == "voice" { try? FileManager.default.removeItem(at: url) }
    }
}

struct AttachmentDraft: Identifiable {
    var id: ObjectIdentifier { ObjectIdentifier(file) }
    let file: ComposerAttachment
    var bytes: Int64?
    var error: String?
}
