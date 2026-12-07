import Foundation

enum DiagnosticKind: String, Codable, Sendable {
    case appStarted = "app_started"
    case audioDeviceChanged = "audio_device_changed"
    case callStarted = "call_started"
    case callConnected = "call_connected"
    case callReconnecting = "call_reconnecting"
    case callReconnected = "call_reconnected"
    case callDisconnected = "call_disconnected"
    case callEnded = "call_ended"
    case workspaceDisconnected = "workspace_disconnected"

    var title: String {
        switch self {
        case .appStarted: "Запуск приложения"
        case .audioDeviceChanged: "Смена аудиоустройства"
        case .callStarted: "Начало вызова"
        case .callConnected: "Вход в звонок"
        case .callReconnecting: "Восстановление звонка"
        case .callReconnected: "Звонок восстановлен"
        case .callDisconnected: "Связь в звонке прервана"
        case .callEnded: "Выход из звонка"
        case .workspaceDisconnected: "Потеря связи с сервером"
        }
    }
}

struct DiagnosticEvent: Codable, Equatable, Sendable {
    let kind: DiagnosticKind
    let time: Int64
}

struct DiagnosticReport: Codable, Identifiable, Sendable {
    let version: [UInt16]
    let build: UInt32
    let macos: [UInt16]
    let events: [DiagnosticEvent]

    var id: Int64 { events.last?.time ?? 0 }
}

struct DiagnosticInboxItem: Decodable, Identifiable {
    let id: Int64
    let received_at: Int64
    let report: DiagnosticReport
}

final class DiagnosticLog: @unchecked Sendable {
    static let shared = DiagnosticLog(file: URL.applicationSupportDirectory
        .appending(path: Bundle.main.bundleIdentifier ?? "ru.generaldigits.kowrk.swift")
        .appending(path: "Diagnostics", directoryHint: .isDirectory)
        .appending(path: "events.json"))

    private let file: URL
    // Every access to the buffer and file is on this queue, never on an audio callback or the main actor.
    private let queue = DispatchQueue(label: "ru.generaldigits.kowrk.diagnostics", qos: .utility)
    private var buffer: [DiagnosticEvent]?

    init(file: URL) {
        self.file = file
    }

    func record(_ kind: DiagnosticKind, at date: Date = .now) {
        let event = DiagnosticEvent(kind: kind, time: Int64(date.timeIntervalSince1970))
        queue.async { [self] in
            var events = recent(at: date)
            guard events.last != event else { return }
            events.append(event)
            events = Array(events.suffix(64))
            buffer = events
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(events).write(to: file, options: .atomic)
            } catch {
                // The in-memory report remains available even if the disk is full.
            }
        }
    }

    func snapshot() async -> DiagnosticReport {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let bundle = Bundle.main
                let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
                let parts = version.split(separator: ".").map { UInt16($0) ?? 0 }
                let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
                let os = ProcessInfo.processInfo.operatingSystemVersion
                continuation.resume(returning: DiagnosticReport(
                    version: Array((parts + [0, 0, 0]).prefix(3)),
                    build: UInt32(build) ?? 0,
                    macos: [os.majorVersion, os.minorVersion, os.patchVersion].map { UInt16(clamping: $0) },
                    events: recent(at: .now)))
            }
        }
    }

    private func recent(at date: Date) -> [DiagnosticEvent] {
        if buffer == nil {
            if let data = try? Data(contentsOf: file), data.count <= 8192 {
                buffer = (try? JSONDecoder().decode([DiagnosticEvent].self, from: data)) ?? []
            } else {
                buffer = []
            }
        }
        let cutoff = Int64(date.timeIntervalSince1970) - 14 * 24 * 3600
        return Array((buffer ?? []).filter { $0.time >= cutoff }.suffix(64))
    }
}
