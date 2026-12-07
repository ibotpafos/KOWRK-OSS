import Foundation

@main
enum CallHandoffTests {
    @MainActor
    static func main() async throws {
        let route = CallHandoff()
        let peer = CallHandoff()
        var events: [String] = []

        route.schedule(after: .zero) { events.append("obsolete route") }
        route.schedule(after: .zero) { events.append("latest route") }
        precondition(CallHandoff.peerReturnDelay > .seconds(5))
        peer.schedule(after: .zero) { events.append("hang up") }
        peer.cancel() // The other participant returned during media handoff.
        let deadline = ContinuousClock.now + .seconds(1)
        while events.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(events == ["latest route"], "only the latest route should be applied")

        peer.schedule(after: .zero) { events.append("peer timed out") }
        let expiry = ContinuousClock.now + .seconds(1)
        while events.count == 1, ContinuousClock.now < expiry {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(events == ["latest route", "peer timed out"], "a real departure still expires")
        print("Call handoff passed: latest route only, peer return cancels hangup, deadline still expires")
    }
}
