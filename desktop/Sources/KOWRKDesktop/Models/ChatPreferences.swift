import CryptoKit
import Foundation

struct ChatPreferences: Codable {
    var drafts: [String: String] = [:]
    var pinned: Set<String> = []
    var muted: Set<String> = []

    func ordered<T: Identifiable>(_ chats: [T]) -> [T] where T.ID == String {
        chats.filter { pinned.contains($0.id) } + chats.filter { !pinned.contains($0.id) }
    }

    static func key(origin: String, account: String) -> String {
        let scope = Data("\(origin.utf8.count):\(origin)\(account)".utf8)
        return "chatPreferences.\(SHA256.hash(data: scope))"
    }

    static func load(_ key: String, from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key),
              let preferences = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return preferences
    }

    func save(_ key: String, to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: key) }
    }
}
