import Foundation

@main
enum DesktopCallLinkTests {
    static func main() {
        let id = "0123456789abcdef0123456789abcdef"
        for conversation in ["team", id] {
            let link = CallLink.url(for: conversation)!
            precondition(CallLink.conversation(in: link) == conversation)
            let deepLink = CallLink.deepLink(for: conversation)!
            precondition(deepLink.scheme == "kowrk")
            precondition(CallLink.conversation(in: deepLink) == conversation)
        }
        for invalid in [
            "https://meet.gdmuz.com.evil.test/join/team",
            "https://other@meet.gdmuz.com/join/team",
            "https://meet.gdmuz.com/join/team?start=true",
            "https://meet.gdmuz.com/r/\(id)",
            "kowrk://join/team/other",
            "kowrk://join/%74eam",
            "kowrk://join/team#other"
        ] {
            precondition(CallLink.conversation(in: invalid) == nil)
        }
        print("Desktop call link passed")
    }
}
