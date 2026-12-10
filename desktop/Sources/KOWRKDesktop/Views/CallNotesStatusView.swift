import AppKit
import SwiftUI

struct CallNotesStatusView: View {
    let notes: WorkspaceCallNotes
    let resumeRecording: () -> Void

    var body: some View {
        if notes.recording || notes.isPaused || notes.processing || notes.error != nil || notes.files != nil {
            HStack(spacing: 9) {
                if notes.recording || notes.isPaused {
                    let duration = Duration.seconds(notes.recordingSeconds).formatted(.time(pattern: .minuteSecond))
                    if notes.isPaused {
                        Label("Пауза записи · \(duration). Звонок продолжается", systemImage: "pause.circle")
                            .foregroundStyle(.orange)
                        Button("Продолжить запись", action: resumeRecording)
                    } else {
                        Label(notes.captureWarning ? "Звук поступает не со всех дорожек · \(duration)"
                              : "Записано \(duration)",
                              systemImage: notes.captureWarning ? "exclamationmark.circle" : "record.circle.fill")
                            .foregroundStyle(notes.captureWarning ? .orange : .red)
                            .accessibilityIdentifier("call-recording-status")
                    }
                } else if notes.processing {
                    ProgressView().controlSize(.small)
                    Text("Расшифровка и итоги готовятся на Mac…")
                } else if let error = notes.error {
                    Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    if notes.canRetry { Button("Повторить", action: notes.retry) }
                } else if let files = notes.files {
                    Button("Итоги звонка") { NSWorkspace.shared.open(files.draft) }
                    Button("Расшифровка") { NSWorkspace.shared.open(files.transcript) }
                }
                Spacer()
                if !notes.recording, !notes.isPaused, let folder = notes.folder {
                    Button("Открыть папку записи") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                }
                if !notes.recording && !notes.isPaused && !notes.processing {
                    Button("Скрыть итоги", systemImage: "xmark", action: notes.clearResult)
                        .labelStyle(.iconOnly)
                }
            }
            .font(.callout)
            .padding(8)
        }
    }
}
