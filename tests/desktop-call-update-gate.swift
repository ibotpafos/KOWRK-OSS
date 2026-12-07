import Foundation

@main
enum CallUpdateGateTests {
    @MainActor static func main() async throws {
        let gate = CallUpdateGate()
        var busy = true
        var installs = 0
        precondition(gate.postponeIfBusy({ busy }, install: { installs += 1 }))
        try await Task.sleep(for: .milliseconds(50))
        precondition(installs == 0, "Sparkle must not restart an ongoing call")
        busy = false
        let deadline = ContinuousClock.now + .seconds(2)
        while installs == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(installs == 1)
        precondition(!gate.postponeIfBusy({ false }, install: { preconditionFailure() }))
        print("Sparkle relaunch waits for the call, then runs once")
    }
}
