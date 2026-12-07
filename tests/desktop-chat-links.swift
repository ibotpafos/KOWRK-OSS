import Foundation

@main
enum DesktopChatLinkTests {
    static func main() {
        let input = "Привет 👋 (https://example.com/путь?q=1), смотри www.apple.com."
        let result = MessageLinks.attributed(input)
        precondition(String(result.characters) == input)
        precondition(result.runs.compactMap(\.link).map(\.absoluteString) == [
            "https://example.com/%D0%BF%D1%83%D1%82%D1%8C?q=1", "http://www.apple.com",
        ])

        let transfer = "https://meet.gdmuz.com/call-handoff#01234567-89ab-4cde-8fab-0123456789ab"
        let message = "Перенос: \(transfer)\nЗвонок: https://meet.gdmuz.com/join/team и kowrk://join/team"
        let detected = MessageLinks.attributed(message).runs.compactMap(\.link)
        precondition(detected.count == 3 && detected.first?.absoluteString == transfer)
        precondition(detected.dropFirst().compactMap { CallLink.conversation(in: $0) } == ["team", "team"])

        let plain = "Обычный текст (👋)"
        let nonWeb = """
            some@example.com file:///etc/hosts custom://example.com
            https://example.com@elsewhere.example.com/a kowrk://handoff/01234567-89ab-4cde-8fab-0123456789ab
            """
        for text in [plain, nonWeb, ""] {
            let result = MessageLinks.attributed(text)
            precondition(result.runs.allSatisfy { $0.link == nil })
            precondition(String(result.characters) == text)
        }
        print("Desktop message links passed")
    }
}
