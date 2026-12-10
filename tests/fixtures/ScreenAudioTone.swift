import AppKit
import AVFoundation

@MainActor
final class ToneWindow: NSObject, NSApplicationDelegate {
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 480),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private var player: AVAudioPlayer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.title = "KOWRK QA Tone 997 Hz"
        let backdrop = NSView()
        backdrop.wantsLayer = true
        backdrop.layer?.backgroundColor = NSColor(srgbRed: 0.81, green: 0.25, blue: 0.93, alpha: 1).cgColor
        window.contentView = backdrop
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        player = try! AVAudioPlayer(contentsOf: Bundle.main.url(forResource: "tone", withExtension: "wav")!)
        player?.numberOfLoops = -1
        player?.volume = 0.25
        precondition(player?.play() == true)
    }
}

@main
enum ToneApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = ToneWindow()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
