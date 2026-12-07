import AVFoundation
import Foundation

@main
struct WorkspacePermissionsTest {
    static func main() async {
        var prompts = 0
        let request = { prompts += 1; return true }
        for (status, expected) in [(AVAuthorizationStatus.authorized, true), (.denied, false), (.restricted, false)] {
            let allowed = await MediaPermission.allowed(status, request: request)
            precondition(allowed == expected)
        }
        precondition(prompts == 0)
        let firstRequest = await MediaPermission.allowed(.notDetermined, request: request)
        precondition(firstRequest && prompts == 1)
        let suite = "kowrk-permissions-tests.\(UUID())"
        let first = UserDefaults(suiteName: suite)!
        defer { first.removePersistentDomain(forName: suite) }
        precondition(BackgroundUpdateRegistration.takeAutomaticAttempt(first))
        let second = UserDefaults(suiteName: suite)!
        precondition(!BackgroundUpdateRegistration.takeAutomaticAttempt(second))
        print("Permissions: no repeat requests for decided media access or background registration")
    }
}
