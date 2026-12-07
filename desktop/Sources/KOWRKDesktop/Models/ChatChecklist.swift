import Foundation

struct ChatChecklist: Decodable {
    struct Item: Decodable {
        let text: String
        let done: Bool
    }

    let revision: Int64
    let title: String
    let items: [Item]

    var completed: Int { items.count(where: \.done) }

    struct Draft {
        let title: String
        let items: [String]

        init(title: String, text: String) {
            self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            items = text.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        var valid: Bool {
            title.utf8.count <= 120 && !title.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
                && (1...20).contains(items.count)
                && items.allSatisfy {
                    $0.utf8.count <= 240 && !$0.unicodeScalars.contains { $0.properties.generalCategory == .control }
                }
        }
    }

    struct Key: Hashable {
        let conversation: String
        let seq: Int64
    }

    struct Request: Encodable {
        let op: String
        var client_id: String? = nil
        var title: String? = nil
        var items: [String]? = nil
        var seq: Int64? = nil
        var item: Int? = nil
        var done: Bool? = nil
    }

    struct Submission: Equatable {
        let id: String
        var sending: Bool
        var error: String? = nil
    }
}
