import Foundation

@main
enum IPhoneCallTransferTests {
    static func main() {
        let id = UUID()
        for link in ["https://handoff/\(id)", "kowrk://join/\(id)", "kowrk://handoff/\(id)?q=1",
                     "kowrk://handoff/\(id)#secret", "kowrk://handoff//\(id)", "kowrk://user@handoff/\(id)"] {
            precondition(IPhoneCallTransfer.returnID(in: URL(string: link)!) == nil)
        }
        precondition(IPhoneCallTransfer.returnID(in: URL(string: "kowrk://handoff/\(id)")!) == id)
        let now = ContinuousClock.now
        let transfer = IPhoneCallTransfer(url: URL(string: "https://example.test/call-handoff")!,
                                          identity: "iphone", expires: now)
        precondition(!transfer.matches("peer", microphone: true, now: now))
        precondition(!transfer.matches("iphone", microphone: false, now: now))
        precondition(transfer.matches("iphone", microphone: true, now: now))
        precondition(!transfer.matches("iphone", microphone: true, now: now + .seconds(90)))
        print("Mac handoff requires the selected iPhone microphone before detaching")
    }
}
