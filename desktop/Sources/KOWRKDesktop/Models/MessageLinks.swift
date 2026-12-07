import Foundation

enum MessageLinks {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func attributed(_ text: String) -> AttributedString {
        guard let detector else { return AttributedString(text) }
        var result = AttributedString()
        var start = text.startIndex
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let url = match.url, isWeb(url) || CallLink.conversation(in: url) != nil,
                  let range = Range(match.range, in: text) else { continue }
            result.append(AttributedString(text[start..<range.lowerBound]))
            var link = AttributedString(text[range])
            link.link = url
            result.append(link)
            start = range.upperBound
        }
        result.append(AttributedString(text[start...]))
        return result
    }

    static func isWeb(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return false }
        return url.host != nil && url.user == nil && url.password == nil
    }
}
