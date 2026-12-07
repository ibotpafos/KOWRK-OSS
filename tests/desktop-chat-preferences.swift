import Foundation

@main
enum ChatPreferencesTests {
    struct Chat: Identifiable { let id: String }

    static func main() {
        let suite = "kowrk-chat-preferences-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let key = ChatPreferences.key(origin: "https://local.test", account: "one")
        let other = ChatPreferences.key(origin: "https://local.test", account: "two")
        let alternate = ChatPreferences.key(origin: "https://another.test", account: "one")
        var preferences = ChatPreferences()
        preferences.drafts["older"] = "Неотправленное сообщение"
        preferences.pinned.insert("older")
        preferences.muted.insert("newest")
        preferences.save(key, to: defaults)

        let reopened = ChatPreferences.load(key, from: UserDefaults(suiteName: suite)!)
        precondition(reopened.drafts["older"] == "Неотправленное сообщение")
        precondition(reopened.muted == ["newest"])
        let chats = ["newest", "next", "older"].map(Chat.init)
        precondition(reopened.ordered(chats).map(\.id) == ["older", "newest", "next"])
        precondition(ChatPreferences.load(other, from: defaults).drafts.isEmpty)
        precondition(ChatPreferences.load(alternate, from: defaults).pinned.isEmpty)
        preferences.drafts.removeAll()
        preferences.save(key, to: defaults)
        let signedOut = ChatPreferences.load(key, from: defaults)
        precondition(signedOut.drafts.isEmpty && signedOut.pinned == ["older"])
        let notices: [String: Int64] = ["message-chatA-100": 100, "message-chatA-101": 101, "message-chatB-5": 5]
        precondition(ChatNotification.ids(in: notices, chat: "chatA", through: 100) == ["message-chatA-100"])
        precondition(ChatNotification.ids(in: notices, chat: "chatB") == ["message-chatB-5"])
        precondition(ChatNotification.incomingSound(enabled: true, muted: false, viewing: true) == .inApp)
        precondition(ChatNotification.incomingSound(enabled: true, muted: false, viewing: false) == .system)
        for viewing in [true, false] {
            precondition(ChatNotification.incomingSound(enabled: true, muted: true, viewing: viewing) == nil)
            precondition(ChatNotification.incomingSound(enabled: false, muted: false, viewing: viewing) == nil)
        }
        print("Chat preferences passed: drafts, pin order, mute, account and server isolation")
    }
}
