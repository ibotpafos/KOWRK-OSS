import AppKit
import OSLog
import QuartzCore
import SwiftUI

@MainActor
final class WorkspacePeekController: NSObject, NSWindowDelegate {
    private weak var window: NSWindow?
    private var store: WorkspaceStore?
    private var reopen: (() -> Void)?
    private var expanded = false
    private var workspaceClosed = false
    private var expandAfterMinimizing = false
    private let presentation = WorkspacePeekPresentation()
    private var host: NSHostingView<WorkspacePeekView>?
    private var hostedNotch: CGSize?
    private var targetFrame: CGRect?
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "KOWRK", category: "WorkspacePeek")

    private lazy var panel: PeekPanel = {
        let panel = PeekPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: true)
        panel.title = "Предпросмотр Коврика"
        panel.setAccessibilityIdentifier("workspace-peek")
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        panel.canHide = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.level = .statusBar
        panel.delegate = self
        panel.onEscape = { [weak self] in
            if self?.expanded == true { self?.collapse() }
        }
        return panel
    }()

    func attach(to window: NSWindow, store: WorkspaceStore, reopen: @escaping () -> Void) {
        self.reopen = reopen
        guard self.window !== window else { return }
        let center = NotificationCenter.default
        center.removeObserver(self)
        self.window = window
        self.store = store
        store.presentIncomingCall = { [weak self] in self?.showIncomingCall() }
        store.hideIncomingCall = { [weak self] in self?.sync() }
        store.revealChat = { [weak self] id in self?.open(id) }
        workspaceClosed = false
        for name in [NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                     NSWindow.didChangeScreenNotification] {
            center.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: window)
        }
        center.addObserver(self, selector: #selector(windowClosed(_:)), name: NSWindow.willCloseNotification, object: window)
        center.addObserver(self, selector: #selector(windowOpened(_:)), name: NSWindow.didBecomeMainNotification, object: window)
        for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                     NSApplication.didChangeScreenParametersNotification] {
            center.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: NSApp)
        }
        sync()
    }

    @objc private func windowChanged(_ notification: Notification) { sync() }

    func openPreview() {
        guard !workspaceClosed, let window else { return }
        if window.isMiniaturized || NSApp.isHidden {
            expand()
        } else {
            expandAfterMinimizing = true
            window.miniaturize(nil)
        }
    }

    private func showIncomingCall() {
        expanded = true
        // orderFrontRegardless cannot display the panel while macOS has hidden the app.
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        show(animate: true)
    }

    private func sync() {
        if store?.incomingCall != nil {
            show()
            return
        }
        guard !workspaceClosed, let window, window.isMiniaturized || NSApp.isHidden else {
            hide()
            return
        }
        if expandAfterMinimizing {
            expandAfterMinimizing = false
            expand()
        } else {
            show()
        }
    }

    @objc private func windowClosed(_ notification: Notification) {
        workspaceClosed = true
        expandAfterMinimizing = false
        sync()
    }

    @objc private func windowOpened(_ notification: Notification) {
        workspaceClosed = false
        sync()
    }

    func windowDidResignKey(_ notification: Notification) {
        if expanded, store?.incomingCall == nil { collapse() }
    }

    private func show(animate: Bool = false) {
        guard let store, let screen = window?.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let bounds = screen.frame
        let notchHeight = screen.safeAreaInsets.top
        let notch: CGRect?
        if notchHeight > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            notch = CGRect(x: bounds.minX + left.width, y: bounds.maxY - notchHeight,
                           width: bounds.width - left.width - right.width, height: notchHeight)
        } else {
            notch = nil
        }
        let placement = WorkspacePeekPlacement(screen: bounds, workArea: screen.visibleFrame, notch: notch)
        let frame = placement.frame(expanded: expanded, chatCount: store.conversations.count,
                                    ringing: store.incomingCall != nil)
        if panel.isVisible, targetFrame == frame { return }
        targetFrame = frame
        let motion = animate && panel.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if host == nil || hostedNotch != notch?.size {
            hostedNotch = notch?.size
            let root = WorkspacePeekView(store: store, presentation: presentation, notch: notch?.size,
                                     toggle: { [weak self] in self?.expand() },
                                     collapse: { [weak self] in self?.collapse() },
                                     openWorkspace: { [weak self] in self?.open($0) })
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            host.safeAreaRegions = []
            self.host = host
            let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
            host.frame = content.bounds
            host.autoresizingMask = [.width, .height]
            content.addSubview(host)
            panel.contentView = content
        }
        // SwiftUI must not animate the host window's size while AppKit is resizing it.
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            presentation.expanded = expanded
        }
        if motion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = expanded ? 0.32 : 0.23
                context.timingFunction = expanded
                    ? CAMediaTimingFunction(controlPoints: 0.18, 0.78, 0.25, 1)
                    : CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
        logger.info("Workspace peek visible: \(self.panel.isVisible), expanded: \(self.expanded), at notch: \(notch != nil)")
    }

    private func expand() {
        expanded = true
        show(animate: true)
        panel.makeKey()
    }

    private func collapse() {
        expanded = false
        show(animate: true)
        panel.resignKey()
    }

    private func hide() {
        expanded = false
        presentation.expanded = false
        targetFrame = nil
        panel.orderOut(nil)
        panel.contentView = nil
        host = nil
    }

    private func open(_ conversation: String?) {
        if let conversation {
            store?.showsSettings = false
            store?.select(conversation)
        }
        guard !workspaceClosed, let window else {
            if NSApp.isHidden { NSApp.unhide(nil) }
            NSApp.activate()
            reopen?()
            return
        }
        hide()
        if NSApp.isHidden { NSApp.unhide(nil) }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

private final class PeekPanel: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.charactersIgnoringModifiers == "\u{1b}" {
            onEscape?()
        } else {
            super.sendEvent(event)
        }
    }
}

struct WorkspacePeekAttachment: NSViewRepresentable {
    let controller: WorkspacePeekController
    let store: WorkspaceStore
    let reopen: () -> Void

    func makeNSView(context: Context) -> WindowProbe {
        let probe = WindowProbe()
        probe.attach = { [weak controller, weak store, reopen] window in
            guard let store else { return }
            controller?.attach(to: window, store: store, reopen: reopen)
        }
        return probe
    }

    func updateNSView(_ nsView: WindowProbe, context: Context) {}

    final class WindowProbe: NSView {
        var attach: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { attach?(window) }
        }
    }
}
