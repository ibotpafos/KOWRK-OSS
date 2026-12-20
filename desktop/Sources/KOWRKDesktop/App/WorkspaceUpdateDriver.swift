import AppKit
import Sparkle
import SwiftUI

@MainActor
final class WorkspaceUpdateDriver: NSObject, SPUUserDriver, NSWindowDelegate {
    private let model = UpdateWindowModel()
    private let callBlocksUpdate: () -> Bool
    private var received: UInt64 = 0
    private var expected: UInt64 = 0
    private var version: String?
    private var panel: NSPanel?

    init(callBlocksUpdate: @escaping () -> Bool) {
        self.callBlocksUpdate = callBlocksUpdate
    }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        show(.init(title: "Проверять обновления автоматически?",
                   detail: "Коврик будет проверять, вышла ли новая версия.",
                   primary: .init("Включить") { reply(.init(automaticUpdateChecks: true, sendSystemProfile: false)) },
                   secondary: .init("Позже") { reply(.init(automaticUpdateChecks: false, sendSystemProfile: false)) }))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        show(.init(title: "Проверяем обновления…", progress: .indeterminate,
                   secondary: .init("Отменить", cancellation)))
    }

    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        guard state.userInitiated else {
            // The workspace banner handles background discovery without taking focus.
            reply(.dismiss)
            return
        }
        version = item.displayVersionString
        let notes = [item.releaseNotesURL, item.fullReleaseNotesURL, item.infoURL]
            .compactMap { $0 }.first { $0.scheme == "https" }
        let releases = URL(string: "https://github.com/ibotpafos/KOWRK-Releases/releases")
        let dismiss = UpdateWindowModel.Action("Позже") { reply(.dismiss) }
        if item.isInformationOnlyUpdate {
            show(.init(title: "Информация о версии \(item.displayVersionString)",
                       notes: notes ?? releases, secondary: dismiss))
        } else if state.stage == .installing {
            showInstallChoice(reply)
        } else {
            show(.init(title: "Доступна версия \(item.displayVersionString)",
                       detail: item.isCriticalUpdate ? "Содержит важные исправления." : nil,
                       notes: notes ?? releases,
                       primary: .init(state.stage == .downloaded ? "Подготовить к установке" : "Загрузить") { reply(.install) },
                       secondary: dismiss,
                       skip: .init("Пропустить версию") { reply(.skip) }))
        }
    }

    // Linked release notes are opened in the browser via the window's «Что нового» link.
    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        show(.init(title: "Подходящее обновление не найдено",
                   detail: (error as NSError).localizedRecoverySuggestion,
                   secondary: .init("Закрыть", acknowledgement)))
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        show(.init(title: "Не удалось обновить Коврик", detail: error.localizedDescription,
                   secondary: .init("Закрыть", acknowledgement)))
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        // Sparkle also starts a new download when it falls back from a delta to the full ZIP.
        received = 0
        expected = 0
        show(.init(title: "Загружаем обновление…", detail: version.map { "Коврик \($0)" },
                   progress: .indeterminate, secondary: .init("Отменить", cancellation)))
    }

    func showDownloadDidReceiveExpectedContentLength(_ length: UInt64) {
        expected = length
        updateDownloadProgress()
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        let (sum, overflow) = received.addingReportingOverflow(length)
        received = overflow ? .max : sum
        updateDownloadProgress()
    }

    private func updateDownloadProgress() {
        let downloaded = ByteCountFormatter.string(fromByteCount: Int64(clamping: received), countStyle: .file)
        if expected > 0 {
            let total = ByteCountFormatter.string(fromByteCount: Int64(clamping: expected), countStyle: .file)
            model.screen.transfer = "\(downloaded) из \(total)"
            model.screen.progress = .fraction(min(Double(received) / Double(expected), 1))
        } else {
            model.screen.transfer = downloaded
            model.screen.progress = .indeterminate
        }
    }

    func showDownloadDidStartExtractingUpdate() {
        show(.init(title: "Подготавливаем обновление…", progress: .indeterminate))
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        if progress.isFinite { model.screen.progress = .fraction(min(max(progress, 0), 1)) }
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        showInstallChoice(reply)
    }

    private func showInstallChoice(_ reply: @escaping (SPUUserUpdateChoice) -> Void) {
        let inCall = callBlocksUpdate()
        show(.init(title: "Обновление готово к установке",
                   detail: inCall ? "Коврик перезапустится после завершения звонка." : nil,
                   primary: .init(inCall ? "Установить после звонка" : "Установить и перезапустить") { [weak self] in
                       let needsToWait = self?.callBlocksUpdate() == true
                       self?.show(.init(title: "Устанавливаем обновление…",
                                        detail: needsToWait ? "Ждём завершения звонка." : nil,
                                        progress: .indeterminate))
                       reply(.install)
                   }, secondary: .init("Позже") { reply(.dismiss) }))
    }

    func showInstallingUpdate(withApplicationTerminated terminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        let inCall = !terminated && callBlocksUpdate()
        show(.init(title: "Устанавливаем обновление…",
                   detail: inCall ? "Ждём завершения звонка." : nil, progress: .indeterminate,
                   primary: terminated || inCall ? nil : .init("Повторить перезапуск", retryTerminatingApplication)))
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        show(.init(title: "Коврик обновлён", secondary: .init("Готово", acknowledgement)))
    }

    func dismissUpdateInstallation() {
        panel?.orderOut(nil)
        panel = nil
        model.screen = .init(title: "")
        version = nil
    }

    func showUpdateInFocus() {
        NSApp.activate()
        panel?.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        model.choose(model.screen.secondary)
        return false
    }

    private func show(_ screen: UpdateWindowModel.Screen) {
        model.screen = screen
        if panel == nil {
            let window = NSPanel(contentRect: .init(x: 0, y: 0, width: 460, height: 260),
                                 styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = "Обновление Коврика"
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.delegate = self
            window.contentViewController = NSHostingController(rootView: UpdateWindowView(model: model))
            window.center()
            window.makeKeyAndOrderFront(nil)
            panel = window
        }
        panel?.standardWindowButton(.closeButton)?.isEnabled = screen.secondary != nil
    }
}

@MainActor
private final class UpdateWindowModel: ObservableObject {
    struct Action {
        let title: String
        let run: () -> Void

        init(_ title: String, _ run: @escaping () -> Void) {
            self.title = title
            self.run = run
        }
    }

    enum Progress {
        case indeterminate
        case fraction(Double)
    }

    struct Screen {
        var title: String
        var detail: String? = nil
        var notes: URL? = nil
        var progress: Progress? = nil
        var transfer: String? = nil
        var primary: Action? = nil
        var secondary: Action? = nil
        var skip: Action? = nil
    }

    @Published var screen = Screen(title: "")

    func choose(_ action: Action?) {
        guard let action else { return }
        screen.primary = nil
        screen.secondary = nil
        screen.skip = nil
        action.run()
    }
}

private struct UpdateWindowView: View {
    @ObservedObject var model: UpdateWindowModel
    @AppStorage("workspaceAppearance") private var appearance = WorkspaceAppearance.system
    private let appIcon = Bundle.main.url(forResource: "KOWRK", withExtension: "icns")
        .flatMap(NSImage.init(contentsOf:)) ?? NSApp.applicationIconImage ?? NSImage(size: .init(width: 48, height: 48))

    var body: some View {
        let screen = model.screen
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Image(nsImage: appIcon)
                    .resizable().frame(width: 48, height: 48)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(screen.title)
                        .font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("update-title")
                    if let detail = screen.detail {
                        Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if let notes = screen.notes { Link("Что нового", destination: notes).font(.callout) }
                }
            }
            if let progress = screen.progress {
                VStack(alignment: .leading, spacing: 7) {
                    switch progress {
                    case .indeterminate: ProgressView().progressViewStyle(.linear)
                    case .fraction(let value): ProgressView(value: value).progressViewStyle(.linear)
                    }
                    if let transfer = screen.transfer {
                        Text(transfer).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .accessibilityIdentifier("update-transfer")
                    }
                }
                .padding(WorkspaceTheme.inset)
                .workspacePanel()
            }
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                if screen.skip != nil {
                    Button("Пропустить версию") { model.choose(model.screen.skip) }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let secondary = screen.secondary {
                    Button(secondary.title) { model.choose(model.screen.secondary) }
                        .workspaceGlassButton()
                        .tint(.secondary)
                        .keyboardShortcut(.cancelAction)
                }
                if let primary = screen.primary {
                    Button(primary.title) { model.choose(model.screen.primary) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 28)
        .padding(.bottom, 20)
        .frame(minWidth: 460, maxWidth: 460, minHeight: 235, alignment: .topLeading)
        .background(WorkspaceTheme.background)
        .tint(WorkspaceTheme.accent)
        .preferredColorScheme(appearance.colorScheme)
    }
}
