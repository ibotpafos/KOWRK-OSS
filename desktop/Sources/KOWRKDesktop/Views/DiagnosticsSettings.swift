import SwiftUI

struct DiagnosticsSettings: View {
    let store: WorkspaceStore
    @State private var draft: DiagnosticReport?

    var body: some View {
        Section("Диагностика") {
            Button("Отчёт об ошибке…", systemImage: "ladybug") {
                Task { draft = await DiagnosticLog.shared.snapshot() }
            }
            .workspaceGlassButton()
            .disabled(store.user == nil || store.diagnosticsBusy)
            .sheet(item: $draft) { report in
                VStack(alignment: .leading, spacing: 12) {
                    Text("Отчёт об ошибке").font(.title2)
                    Text("Отчёт получит владелец рабочей площадки. Переписка, вложения, записи звонков и названия устройств не включаются.")
                        .foregroundStyle(.secondary)
                    ScrollView { DiagnosticDetails(report: report) }
                        .frame(minHeight: 170, maxHeight: 290)
                    WorkspaceActionBar {
                        Button("Отмена", role: .cancel) { draft = nil }
                        Button("Отправить владельцу") {
                            store.submitDiagnostic(report)
                            draft = nil
                        }
                        .foregroundStyle(WorkspaceTheme.accent)
                        .disabled(store.user == nil || store.diagnosticsBusy)
                    }
                    .buttonStyle(WorkspaceActionButtonStyle())
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(20)
                .frame(width: 460)
            }
            if store.user == nil {
                Text("Для отправки войдите в рабочую площадку.").font(.caption).foregroundStyle(.secondary)
            }
            if store.diagnosticsBusy { ProgressView().controlSize(.small) }
            if let message = store.diagnosticsMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
        if store.membersAllowed {
            Section("Отчёты команды") {
                Button("Загрузить отчёты", action: store.loadDiagnostics)
                    .workspaceGlassButton()
                    .disabled(store.diagnosticsBusy)
                if let reports = store.diagnosticReports {
                    Text(reports.isEmpty ? "Нет отчётов." : "Загружено отчётов: \(reports.count)")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(reports) { item in
                        DisclosureGroup("№\(item.id) · \(formatTime(item.received_at))") {
                            DiagnosticDetails(report: item.report)
                        }
                    }
                }
            }
        }
    }
}

private struct DiagnosticDetails: View {
    let report: DiagnosticReport

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let app = report.version.map(String.init).joined(separator: ".")
            let macos = report.macos.map(String.init).joined(separator: ".")
            Text("Коврик \(app) (\(report.build)) · macOS \(macos)").font(.headline)
            if report.events.isEmpty { Text("Пока нет технических событий.").foregroundStyle(.secondary) }
            ForEach(Array(report.events.enumerated()), id: \.offset) { _, event in
                Text("\(formatTime(event.time)) · \(event.kind.title)").font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }
}

private func formatTime(_ time: Int64) -> String {
    Date(timeIntervalSince1970: TimeInterval(time)).formatted(date: .abbreviated, time: .standard)
}
