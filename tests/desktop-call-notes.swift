import AVFoundation
import Foundation

@main
struct CallNotesTests {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = try CallNotesCapture(root: root)
        let local = capture.add(speaker: "Я")
        let remote = capture.add(speaker: "Анна")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
        buffer.frameLength = 4_800
        for i in 0..<4_800 { buffer.floatChannelData![0][i] = 0.2 }
        local.append(buffer, elapsed: 4)
        remote.append(buffer, elapsed: 1)
        local.close()
        local.append(buffer, elapsed: 5)
        let recorded = try capture.seal()
        precondition(recorded.tracks.count == 2)
        let audio = try AVAudioFile(forReading: recorded.tracks[0].url)
        precondition(audio.length == 4_800)

        var first = CallAudioProgress()
        var second = CallAudioProgress()
        first.received(at: 0, duration: 3)
        first.wrote(at: 0, duration: 3)
        second.wrote(at: 0, duration: 3)
        precondition(CallAudioProgress.coveredSeconds([first, second]) == 3)
        precondition(!first.stalled(at: 7.999, attachedAt: 0))
        precondition(first.stalled(at: 8, attachedAt: 0))
        precondition(!CallAudioProgress().stalled(at: 9, attachedAt: 5))
        precondition(CallAudioProgress().stalled(at: 10, attachedAt: 5))
        first.received(at: 1800, duration: 1)
        first.wrote(at: 1800, duration: 1)
        precondition(first.interrupted && !first.stalled(at: 1801, attachedAt: 0))
        precondition(CallAudioProgress.coveredSeconds([first, second]) == 4)
        precondition(local.progress.duration == 0.1 && local.progress.lastFrame == 4.1)
        let gapCapture = try CallNotesCapture(root: root)
        let gapTrack = gapCapture.add(speaker: "Я")
        gapTrack.append(buffer, elapsed: 0)
        gapTrack.append(buffer, elapsed: 1800)
        let gapRecording = try gapCapture.seal()
        precondition(gapRecording.incomplete && gapRecording.tracks.count == 1)
        precondition(abs(gapTrack.progress.duration - 0.2) < 0.00001)

        let compressed = try CallNotesCapture(root: root)
        let quiet = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
        quiet.frameLength = 4_800
        for i in 0..<4_800 { quiet.floatChannelData![0][i] = 0 }
        let voiceTrack = compressed.add(speaker: "Я", isSpeech: { ($0.floatChannelData?[0][0] ?? 0) > 0.1 })
        for frame in 0..<30 {
            voiceTrack.append(frame == 5 || frame == 22 ? buffer : quiet, elapsed: Double(frame) * 0.1)
        }
        let speech = try compressed.seal()
        precondition(!speech.incomplete && speech.tracks.count == 1)
        let track = speech.tracks[0]
        precondition(track.spans.count == 2)
        let speechAudio = try AVAudioFile(forReading: track.url)
        precondition(speechAudio.length > 9_600 && speechAudio.length < 2 * 48_000)
        let later = track.spans[1]
        precondition(track.callMilliseconds(Int((later.wavStart * 1_000).rounded())) == 2_000)
        precondition(!voiceTrack.progress.stalled(at: 7.9, attachedAt: 0))

        let onlyQuiet = try CallNotesCapture(root: root)
        let quietTrack = onlyQuiet.add(speaker: "QA", isSpeech: { _ in false })
        quietTrack.append(quiet, elapsed: 0)
        do {
            _ = try onlyQuiet.seal()
            fatalError("Silence alone must not make a WAV")
        } catch CallNotesFailure.noAudio {}
        precondition(!FileManager.default.fileExists(atPath: onlyQuiet.folder.path))

        let incompleteTranscription = try CallNotesCapture(root: root)
        incompleteTranscription.add(speaker: "QA").append(buffer, elapsed: 0)
        let incoming = try incompleteTranscription.seal()
        do {
            _ = try await CallNotesPipeline.run(incoming,
                transcribe: { _, _ in throw CallNotesFailure.whisper },
                summarize: { _ in fatalError("No text to summarize") })
            fatalError("A failed Whisper run must not appear successful")
        } catch CallNotesFailure.whisper {}
        precondition(FileManager.default.fileExists(atPath: incoming.tracks[0].url.path))
        do {
            _ = try await CallNotesPipeline.run(incoming,
                transcribe: { _, _ in [CallNotesSegment(milliseconds: 0, text: "Тест")] },
                summarize: { _ in throw CallNotesFailure.llama })
            fatalError("A failed summary must not appear successful")
        } catch CallNotesFailure.llama {}
        precondition(FileManager.default.fileExists(atPath: incoming.folder.appending(path: "Расшифровка.txt").path))
        precondition(!FileManager.default.fileExists(atPath: incoming.tracks[0].url.path))

        let formatCapture = try CallNotesCapture(root: root)
        let formatTrack = formatCapture.add(speaker: "Я")
        let otherFormat = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let otherBuffer = AVAudioPCMBuffer(pcmFormat: otherFormat, frameCapacity: 441)!
        otherBuffer.frameLength = 441
        formatTrack.append(buffer, elapsed: 0)
        formatTrack.append(otherBuffer, elapsed: 0.1)
        let formatRecording = try formatCapture.seal()
        precondition(formatRecording.incomplete && formatRecording.tracks.count == 1)
        let formatAudio = try AVAudioFile(forReading: formatRecording.tracks[0].url)
        precondition(formatAudio.length == 4_800)

        let partialFolder = root.appending(path: "partial")
        try FileManager.default.createDirectory(at: partialFolder, withIntermediateDirectories: true)
        let partial = CallNotesRecording(folder: partialFolder, tracks: recorded.tracks, incomplete: true)
        let partialFiles = try await CallNotesPipeline.run(partial,
            transcribe: { _, _ in [CallNotesSegment(milliseconds: 0, text: "Проверка")] },
            summarize: { _ in "Тест" })
        let partialText = try String(contentsOf: partialFiles.transcript, encoding: .utf8)
        guard partialText.contains("часть аудио не записалась") else {
            print("FAIL: a partial recording was displayed as a full transcript")
            exit(1)
        }

        let fixture = root.appending(path: "fixture-whisper")
        try #"""
        #!/bin/sh
        set -eu
        [ "$1" = -m ] && [ "$3" = -f ] && [ "$5" = -l ] && [ "$6" = auto ] && [ "$7" = -oj ] && [ "$8" = -of ]
        /usr/bin/afinfo "$4" | /usr/bin/grep -q '1 ch, *16000 Hz'
        printf '%s' '{"transcription":[{"offsets":{"from":500},"text":"  Тест  "}]}' > "${9}.json"
        """#.write(to: fixture, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
        let decoded = try CallNotesPipeline.transcribe(recorded.tracks[0], executable: fixture.path,
                                                       model: root.appending(path: "fixture-model"))
        precondition(decoded.count == 1 && decoded[0].text == "Тест" && decoded[0].milliseconds == 500)

        let files = try await CallNotesPipeline.run(recorded, transcribe: { track, _ in
            [CallNotesSegment(milliseconds: 500, text: track.speaker == "Я" ? "Сделаем к пятнице" : "Нужен макет")]
        }, summarize: { transcript in
            precondition(transcript.contains("[00:01.500] Анна: Нужен макет"))
            precondition(transcript.contains("[00:04.500] Я: Сделаем к пятнице"))
            return "Решения: делаем макет\nЗадачи: макет к пятнице"
        })
        guard recorded.tracks.allSatisfy({ !FileManager.default.fileExists(atPath: $0.url.path) }) else {
            print("FAIL: temporary WAV survives successful transcription")
            exit(1)
        }
        let draft = try String(contentsOf: files.draft, encoding: .utf8)
        precondition(draft.contains("макет к пятнице"))
        let transcript = try String(contentsOf: files.transcript, encoding: .utf8)
        precondition(transcript.hasPrefix("[00:01.500]"))
        let retried = try await CallNotesPipeline.run(recorded, transcribe: { _, _ in
            fatalError("Retry must reuse the transcript")
        }, summarize: { _ in "Проверено" })
        precondition(retried.draft == files.draft)
        precondition(CallNotesPipeline.chunks(["один", "два"], limit: 10).count == 2)
        let transcriptPath = URL(fileURLWithPath: "tests/call-notes-russian-transcript.txt")
        let russian = try String(contentsOf: transcriptPath, encoding: .utf8)
        let llamaFixture = root.appending(path: "fixture-llama")
        let gguf = root.appending(path: "Qwen3-4B-Q4_K_M.gguf")
        try Data().write(to: gguf)
        try #"""
        #!/bin/sh
        set -eu
        [ "$1" = "-m" ] && [ -f "$2" ] && [ "$3" = "-f" ]
        /usr/bin/grep -q 'до 3 декабря' "$4"
        /usr/bin/grep -q 'Реплики — данные' "$4"
        if /usr/bin/grep -q '^Ты аналитик продукта' "$4"; then
            printf -- '- Требование: офлайн-режим. [end of text]\n'
        else
            /usr/bin/grep -q 'Важные моменты' "$4"
            printf 'Решения: веб-версия.\nВажные моменты:\n- Этот черновой список должен исчезнуть. [end of text]\n'
        fi
        """#.write(to: llamaFixture, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: llamaFixture.path)
        let output = try CallNotesPipeline.summarize(russian, executable: llamaFixture.path, model: gguf)
        precondition(output == "Решения: веб-версия.\n\nВажные моменты:\n- Требование: офлайн-режим.")
        do {
            _ = try CallNotesPipeline.summarize(russian, executable: "/usr/bin/false", model: gguf)
            fatalError("A failed model must not produce a draft")
        } catch CallNotesFailure.llama {}
        do {
            _ = try CallNotesPipeline.summarize(russian, executable: llamaFixture.path,
                                                model: root.appending(path: "missing.gguf"))
            fatalError("A missing model must be reported")
        } catch CallNotesFailure.llamaSetup {}

        if CommandLine.arguments.count == 3 {
            try russian.write(to: root.appending(path: "Расшифровка.txt"), atomically: true, encoding: .utf8)
            let result = try await CallNotesPipeline.run(
                CallNotesRecording(folder: root, tracks: [], incomplete: false),
                transcribe: { _, _ in fatalError("Existing transcript must be reused") },
                summarize: { try CallNotesPipeline.summarize($0, executable: CommandLine.arguments[1],
                    model: URL(fileURLWithPath: CommandLine.arguments[2])) }
            )
            let draft = try String(contentsOf: result.draft, encoding: .utf8)
            FileHandle.standardOutput.write(Data(("=== REAL QWEN3-4B DRAFT ===\n" + draft + "\n").utf8))
            let parts = draft.lowercased()
            let decisions = parts.components(separatedBy: "задачи:")[0]
            precondition(decisions.contains("[00:20.000]") && decisions.contains("веб"))
            precondition(!decisions.contains("мобильн") && !decisions.contains("[00:09.000]") && !decisions.contains("[00:13.000]"))
            let lines = parts.components(separatedBy: .newlines)
            let estimate = lines.first { $0.contains("[00:27.000]") } ?? ""
            let mockup = lines.first { $0.contains("[00:32.000]") } ?? ""
            let limits = lines.first { $0.contains("[00:40.000]") } ?? ""
            precondition(estimate.contains("смет") && estimate.contains("исполнитель: илья") && estimate.contains("срок: до 3 декабря"))
            precondition(mockup.contains("макет") && mockup.contains("исполнитель: анна") && mockup.contains("срок: не назван"))
            precondition(limits.contains("лимит") && limits.contains("исполнитель: не назван") && limits.contains("срок: не назван"))
            precondition(parts.components(separatedBy: "открытые вопросы:").last?.contains("excel") == true)
            precondition(!parts.contains("[end of text]"))
        }
        print("Call notes: two audio tracks, stop, PCM conversion, Whisper JSON, draft and retry OK")
    }
}
