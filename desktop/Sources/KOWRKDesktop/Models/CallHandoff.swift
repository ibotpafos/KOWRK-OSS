import Foundation

@MainActor
final class CallHandoff {
    static let audioRouteDelay: Duration = .milliseconds(450)
    static let peerReturnDelay: Duration = .seconds(30)

    private var pending: Task<Void, Never>?

    func schedule(after delay: Duration, _ action: @escaping @MainActor () -> Void) {
        cancel()
        pending = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, let self else { return }
            pending = nil
            action()
        }
    }

    func cancel() {
        pending?.cancel()
        pending = nil
    }
}
