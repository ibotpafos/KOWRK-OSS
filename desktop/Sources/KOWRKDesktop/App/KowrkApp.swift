import AppKit
import OSLog
import ServiceManagement
import Sparkle
import SwiftUI

@main
struct KowrkApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: KowrkAppDelegate
    @State private var store = WorkspaceStore()
    @State private var peek = WorkspacePeekController()
    @Environment(\.openWindow) private var openWindow
    @AppStorage("workspaceAppearance") private var appearance = WorkspaceAppearance.system

    var body: some Scene {
        Window("Коврик", id: "workspace") {
            VStack(spacing: 0) {
                WorkspaceUpdateBanner(appDelegate: appDelegate)
                WorkspaceView(store: store, appearance: $appearance)
            }
                .frame(minWidth: 760, minHeight: 520)
                .toolbar(removing: .title)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .background {
                    WorkspacePeekAttachment(controller: peek, store: store) { openWindow(id: "workspace") }
                }
                .preferredColorScheme(appearance.colorScheme)
                .tint(WorkspaceTheme.accent)
                .onAppear {
                    appDelegate.callBlocksUpdate = { store.callBlocksUpdate }
                    appDelegate.reopenWorkspace = { openWindow(id: "workspace") }
                    appDelegate.prepareToQuit = { [weak store] in store?.call.notes.prepareToQuit() }
                    store.startListening()
                }
                .onOpenURL { url in
                    if let id = IPhoneCallTransfer.returnID(in: url) {
                        openWindow(id: "workspace")
                        store.showsSettings = false
                        store.continuePhoneCall(id)
                        return
                    }
                    guard let id = CallLink.conversation(in: url) else { return }
                    openWindow(id: "workspace")
                    store.showsSettings = false
                    store.openCallLink(id)
                }
        }
        .defaultSize(width: 1120, height: 720)
        .windowResizability(.contentMinSize)
        .commands {
            WorkspaceCommands(store: store, peek: peek)
            if let updater = appDelegate.updater {
                CommandGroup(after: .appInfo) {
                    CheckForUpdatesButton(controller: updater)
                    Button("Настройки фоновых обновлений…", action: appDelegate.openBackgroundUpdateSettings)
                }
            }
        }
    }
}

@MainActor
private final class KowrkAppDelegate: NSObject, NSApplicationDelegate, SPUUpdaterDelegate, ObservableObject {
    private let logger = Logger(subsystem: "ru.generaldigits.kowrk", category: "Updates")
    @Published private(set) var availableUpdate: SUAppcastItem?
    var callBlocksUpdate: () -> Bool = { false }
    private let updateGate = CallUpdateGate()
    private lazy var updateWindow = WorkspaceUpdateDriver { [weak self] in self?.callBlocksUpdate() ?? false }
    lazy var updater: SPUUpdater? = {
        guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return nil }
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: updateWindow, delegate: self)
        do {
            try updater.start()
        } catch {
            logger.error("Could not start Sparkle: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        if updater.automaticallyChecksForUpdates { updater.checkForUpdatesInBackground() }
        return updater
    }()

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        availableUpdate = item
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        availableUpdate = nil
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice,
                 forUpdate item: SUAppcastItem, state: SPUUserUpdateState) {
        if choice == .skip, availableUpdate?.versionString == item.versionString {
            availableUpdate = nil
        }
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock install: @escaping () -> Void) -> Bool {
        updateGate.postponeIfBusy({ [weak self] in self?.callBlocksUpdate() ?? false }, install: install)
    }

    var reopenWorkspace: (() -> Void)?
    var prepareToQuit: (() -> Task<Void, Never>?)?
    private var finishingRecording = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if finishingRecording { return .terminateLater }
        guard let seal = prepareToQuit?() else { return .terminateNow }
        finishingRecording = true
        Task {
            await seal.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DiagnosticLog.shared.record(.appStarted)
        guard let service = backgroundUpdateService,
              BackgroundUpdateRegistration.takeAutomaticAttempt() else { return }
        registerBackgroundUpdate(service)
    }

    func openBackgroundUpdateSettings() {
        if let service = backgroundUpdateService { registerBackgroundUpdate(service) }
        SMAppService.openSystemSettingsLoginItems()
    }

    private var backgroundUpdateService: SMAppService? {
        let plist = "ru.generaldigits.kowrk.updates.plist"
        let path = Bundle.main.bundleURL.resolvingSymlinksInPath().deletingLastPathComponent().path
        let installed = FileManager.default.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask])
        guard installed.contains(where: { $0.resolvingSymlinksInPath().path == path }),
              Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil,
              FileManager.default.fileExists(atPath: Bundle.main.bundleURL
                  .appending(path: "Contents/Library/LaunchAgents/\(plist)").path)
        else { return nil }
        return SMAppService.agent(plistName: plist)
    }

    private func registerBackgroundUpdate(_ service: SMAppService) {
        guard service.status == .notRegistered else { return }
        do {
            try service.register()
        } catch {
            Logger(subsystem: "ru.generaldigits.kowrk.updates", category: "ServiceManagement")
                .error("Could not register agent: \(error.localizedDescription, privacy: .public)")
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag, let reopenWorkspace else { return true }
        reopenWorkspace()
        return false
    }
}

private struct WorkspaceUpdateBanner: View {
    @ObservedObject var appDelegate: KowrkAppDelegate

    var body: some View {
        if let item = appDelegate.availableUpdate, let controller = appDelegate.updater {
            HStack {
                Label("Доступно обновление \(item.displayVersionString)", systemImage: "arrow.down.circle")
                Spacer()
                CheckForUpdatesButton(controller: controller, title: "Обновить…")
                    .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, WorkspaceTheme.inset)
            .padding(.vertical, 8)
            .background(WorkspaceTheme.field)
        }
    }
}

private struct CheckForUpdatesButton: View {
    let controller: SPUUpdater
    var title = "Проверить обновления…"
    @State private var canCheck = false

    var body: some View {
        Button(title) { controller.checkForUpdates() }
            .disabled(!canCheck)
            .onReceive(controller.publisher(for: \.canCheckForUpdates)) { canCheck = $0 }
    }
}

private struct WorkspaceCommands: Commands {
    let store: WorkspaceStore
    let peek: WorkspacePeekController
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.searchConversations) private var search
    @FocusedValue(\.startConversation) private var start

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Настройки…") {
                store.showsSettings = true
                openWindow(id: "workspace")
            }
            .keyboardShortcut(",")
        }
        CommandMenu("Рабочая площадка") {
            Button("Открыть Коврик") { openWindow(id: "workspace") }
            Button("Предпросмотр Коврика", action: peek.openPreview)
                .keyboardShortcut("m", modifiers: [.command, .shift])
            Divider()
            Button("Новый чат") { start?() }
                .keyboardShortcut("n")
                .disabled(start == nil || store.showsSettings)
            Button("Поиск диалогов") { search?() }
                .keyboardShortcut("k")
                .disabled(search == nil || store.showsSettings)
            Divider()
            Button("Обновить список диалогов", action: store.refresh)
                .keyboardShortcut("r")
                .disabled(store.user == nil)
        }
    }
}

extension FocusedValues {
    var searchConversations: (() -> Void)? {
        get { self[SearchConversationsKey.self] }
        set { self[SearchConversationsKey.self] = newValue }
    }

    var startConversation: (() -> Void)? {
        get { self[StartConversationKey.self] }
        set { self[StartConversationKey.self] = newValue }
    }
}

private struct SearchConversationsKey: FocusedValueKey { typealias Value = () -> Void }
private struct StartConversationKey: FocusedValueKey { typealias Value = () -> Void }
