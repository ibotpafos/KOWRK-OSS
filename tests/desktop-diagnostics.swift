import Foundation

@main
enum DiagnosticTests {
    static func main() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "diagnostics.json")
        let clock = Date()
        let log = DiagnosticLog(file: file)
        for i in 0..<70 {
            log.record(.callConnected, at: clock.addingTimeInterval(Double(i - 70)))
        }
        log.record(.audioDeviceChanged, at: clock)
        log.record(.audioDeviceChanged, at: clock)
        let original = await log.snapshot()
        let restored = await DiagnosticLog(file: file).snapshot()
        precondition(restored.events == original.events)
        precondition(restored.events.count == 64)
        precondition(restored.events.last?.kind == .audioDeviceChanged)
        let json = try JSONEncoder().encode(restored)
        let fields = try JSONSerialization.jsonObject(with: json) as! [String: Any]
        precondition(Set(fields.keys) == ["version", "build", "macos", "events"])
        precondition(((fields["events"] as! [[String: Any]]).last?["kind"] as? String) == "audio_device_changed")
        print("Diagnostics: disk replay, typed payload, coalescing and 64-event cap passed")
    }
}
