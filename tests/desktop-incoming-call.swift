@main
enum DesktopIncomingCallTests {
    static func main() {
        var alert = IncomingCallAlert()
        precondition(alert.receive("first", active: true, incoming: true, currentCall: nil))
        precondition(!alert.receive("first", active: true, incoming: true, currentCall: nil))
        precondition(alert.conversationID == "first")

        // The other caller hangs up while the event stream is offline.
        alert.connectionChanged(connected: false)
        precondition(alert.conversationID == nil)
        alert.connectionChanged(connected: true)
        precondition(alert.conversationID == nil)

        precondition(!alert.receive("first", active: false, incoming: false, currentCall: nil))
        precondition(alert.conversationID == nil)
        precondition(alert.receive("second", active: true, incoming: true, currentCall: nil))
        precondition(!alert.receive("first", active: false, incoming: false, currentCall: nil))
        precondition(alert.conversationID == "second")
        precondition(!alert.receive("second", active: false, incoming: false, currentCall: nil))
        precondition(alert.conversationID == nil)
        print("Incoming call disconnect and recovery passed")
    }
}
