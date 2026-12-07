import Foundation

@MainActor
final class CallUpdateGate {
    private var deferred: Task<Void, Never>?

    /// Return true to let Sparkle keep its verified update ready without quitting KOWRK.
    func postponeIfBusy(_ busy: @escaping @MainActor () -> Bool,
                        install: @escaping @MainActor () -> Void) -> Bool {
        guard busy() else { return false }
        deferred?.cancel()
        deferred = Task {
            while busy() {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            install()
        }
        return true
    }
}
