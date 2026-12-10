import Foundation

enum ChatNotification {
    static let soundsKey = "chatSoundsEnabled"

    enum Sound {
        case inApp, system
    }

    static func incomingSound(enabled: Bool, muted: Bool, viewing: Bool) -> Sound? {
        guard enabled, !muted else { return nil }
        return viewing ? .inApp : .system
    }

    static func ids(in notices: [String: Int64], chat: String, through seq: Int64 = .max) -> [String] {
        let prefix = "message-\(chat)-"
        return notices.compactMap { id, number in
            id.hasPrefix(prefix) && number <= seq ? id : nil
        }
    }
}

struct Person: Decodable, Identifiable {
    let id: String
    let name: String
    let online: Bool?
    let last_seen: Int64?
}

struct Presence {
    let online: Bool
    let lastSeen: Date?

    init(online: Bool, lastSeen: Int64?) {
        self.online = online
        self.lastSeen = lastSeen.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }
}

struct Conversation: Decodable, Identifiable {
    let id: String
    let title: String
    let kind: String
    var call_active: Bool
    let peer_read: Int64?
    let peer_id: String?
    var unread: Int64?
    var updated_at: Int64?

    var unreadCount: Int { Int(unread ?? 0) }

    var isTeam: Bool { kind == "team" }
}

struct Message: Decodable, Identifiable {
    struct Attachment: Codable, Identifiable {
        let id: String
        let name: String
        let size: Int64
        let kind: String
        let waveform: VoiceWaveform?
    }

    let seq: Int64
    let conversation_id: String
    let client_id: String
    let sender: Person
    let kind: String
    let text: String?
    let attachment: Attachment?
    let checklist: ChatChecklist?
    let created_at: Int64

    var id: Int64 { seq }
    var date: Date { Date(timeIntervalSince1970: TimeInterval(created_at)) }
    var callLink: String? { text.flatMap { CallLink.conversation(in: $0) } }
    var preview: String {
        if let checklist { return checklist.title }
        if callLink != nil { return "Приглашение в звонок" }
        return text ?? (kind == "voice" ? "Голосовое сообщение" : attachment?.name ?? "Файл")
    }
}

extension Message.Attachment {
    static let imageExtensions: Set<String> =
        ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff"]

    var imageExtension: String? {
        guard kind == "file" else { return nil }
        let suffix = URL(fileURLWithPath: name).pathExtension.lowercased()
        return Self.imageExtensions.contains(suffix) ? suffix : nil
    }

    var isImage: Bool { imageExtension != nil }
    var usesInlinePreview: Bool { isImage && size <= 4 * 1024 * 1024 }
}

struct Member: Decodable, Identifiable {
    let email: String
    let name: String
    let enabled: Bool

    var id: String { email }
}

struct PendingMessage: Identifiable {
    let id: String
    let conversation: String
    let text: String
    let kind: String
    let waveform: VoiceWaveform?
    var error: String?
}

struct Command: Encodable {
    let type: String
    var conversation_id: String? = nil
    var user_id: String? = nil
    var client_id: String? = nil
    var text: String? = nil
    var before: Int64? = nil
    var after: Int64? = nil
    var seq: Int64? = nil
    var path: String? = nil
    var kind: String? = nil
    var request_id: String? = nil
    var start: Bool? = nil
    var attachment: Message.Attachment? = nil
    var waveform: VoiceWaveform? = nil
    var query: String? = nil
    var verb: String? = nil
    var email: String? = nil
    var call_id: String? = nil
    var action: String? = nil
    var report: DiagnosticReport? = nil
    var room: String? = nil
    var handoff_code: String? = nil
    var encrypted: Bool? = nil
    var checklist: ChatChecklist.Request? = nil
}

struct CoreEvent: Decodable {
    struct Wire: Decodable {
        let type: String
        let conversation_id: String?
        let active: Bool?
        let incoming: Bool?
        let call_id: String?
        let caller_id: String?
        let caller_name: String?
        let encrypted: Bool?
        let status: String?
        let reader_id: String?
        let seq: Int64?
        let user_id: String?
        let online: Bool?
        let last_seen: Int64?
        let client_id: String?
        let message: MessageOrError?
    }

    enum MessageOrError: Decodable {
        case message(Message)
        case error(String)

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let error = try? container.decode(String.self) {
                self = .error(error)
            } else {
                self = .message(try container.decode(Message.self))
            }
        }
    }

    let type: String
    let user: Person?
    let legacy_outbox: Bool?
    let users: [Person]?
    let conversations: [Conversation]?
    let conversation: Conversation?
    let conversation_id: String?
    let client_id: String?
    let text: String?
    let connected: Bool?
    let messages: [Message]?
    let before: Int64?
    let after: Int64?
    let seq: Int64?
    let message: String?
    let event: Wire?
    let kind: String?
    let name: String?
    let bytes: Int64?
    let request_id: String?
    let login_url: URL?
    let call_url: String?
    let call_token: String?
    let encrypted: Bool?
    let call_id: String?
    let handoff_identity: String?
    let handoff_expires_in: Int?
    let waveform: VoiceWaveform?
    let query: String?
    let members: [Member]?
    let forbidden: Bool?
    let report_id: Int64?
    let reports: [DiagnosticInboxItem]?
}

struct ProtectedCallPrompt: Identifiable {
    let id = UUID()
    let conversation: String
    var incomingID: String? = nil
    var video = false
    var returnTicket: CoreEvent? = nil
}
