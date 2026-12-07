import Foundation

enum CallLink {
    static func url(for conversation: String) -> URL? {
        guard valid(conversation) else { return nil }
        return URL(string: "https://meet.gdmuz.com/join/\(conversation)")
    }

    static func deepLink(for conversation: String) -> URL? {
        guard valid(conversation) else { return nil }
        return URL(string: "kowrk://join/\(conversation)")
    }

    static func conversation(in text: String) -> String? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return conversation(in: url)
    }

    static func conversation(in url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.query == nil, parts.fragment == nil else { return nil }
        let prefix: String
        switch (parts.scheme?.lowercased(), parts.host?.lowercased()) {
        case ("https", "meet.gdmuz.com"): prefix = "/join/"
        case ("kowrk", "join"): prefix = "/"
        default: return nil
        }
        guard parts.percentEncodedPath.hasPrefix(prefix) else { return nil }
        let id = String(parts.percentEncodedPath.dropFirst(prefix.count))
        return valid(id) ? id : nil
    }

    private static func valid(_ id: String) -> Bool {
        id == "team" || (id.utf8.count == 32 && id.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        })
    }
}
