import AppKit
import OSLog
import Sparkle

@main
@MainActor
struct UpdateAgent {
    static func main() {
        let logger = Logger(subsystem: "ru.generaldigits.kowrk.updates", category: "Sparkle")
        let app = Bundle.main.bundleURL.resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard let host = Bundle(url: app), let identifier = host.bundleIdentifier,
              host.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return }
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains(where: {
            $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
        }) else {
            logger.info("KOWRK is already running; skipping agent check")
            return
        }

        let driver = BackgroundUserDriver()
        let updater = SPUUpdater(hostBundle: host, applicationBundle: host, userDriver: driver, delegate: driver)
        guard updater.automaticallyChecksForUpdates, updater.automaticallyDownloadsUpdates else { return }
        do {
            try updater.start()
        } catch {
            logger.error("Could not start Sparkle: \(error.localizedDescription, privacy: .public)")
            return
        }
        updater.checkForUpdatesInBackground()
        let deadline = ProcessInfo.processInfo.systemUptime + 600
        while updater.sessionInProgress, ProcessInfo.processInfo.systemUptime < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
        }
        if updater.sessionInProgress { logger.error("Background update session timed out") }
    }
}

@MainActor
private final class BackgroundUserDriver: NSObject, SPUUserDriver, SPUUpdaterDelegate {
    private let logger = Logger(subsystem: "ru.generaldigits.kowrk.updates", category: "Sparkle")

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        if let error { logger.info("Update check ended: \(error.localizedDescription, privacy: .public)") }
    }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) { cancellation() }
    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) { reply(.dismiss) }
    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}
    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func showDownloadInitiated(cancellation: @escaping () -> Void) {}
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    func showDownloadDidReceiveData(ofLength length: UInt64) {}
    func showDownloadDidStartExtractingUpdate() {}
    func showExtractionReceivedProgress(_ progress: Double) {}
    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) { reply(.dismiss) }
    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool,
                              retryTerminatingApplication: @escaping () -> Void) {}
    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func dismissUpdateInstallation() {}
}
