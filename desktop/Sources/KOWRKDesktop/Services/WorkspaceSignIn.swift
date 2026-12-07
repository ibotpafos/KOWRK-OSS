import AppKit
import AuthenticationServices

@MainActor
final class WorkspaceSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let window: NSWindow
    private var session: ASWebAuthenticationSession?

    init(window: NSWindow) {
        self.window = window
    }

    func start(_ url: URL, onFailure: @escaping @MainActor (Bool) -> Void) -> Bool {
        let session = ASWebAuthenticationSession(url: url, callback: .customScheme("kowrk-auth")) { _, error in
            guard let error else { return }
            let canceled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
            Task { @MainActor in onFailure(canceled) }
        }
        session.presentationContextProvider = self
        self.session = session
        return session.start()
    }

    func stop() {
        session?.cancel()
        session = nil
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
}
