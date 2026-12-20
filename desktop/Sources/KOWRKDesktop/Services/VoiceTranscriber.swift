import AVFoundation
import Foundation
import Speech

enum TranscriptLanguage: String {
    case automatic
    case russian = "ru-RU"
    case english = "en-US"

    static let spoken: [Self] = [.russian, .english]

    var title: String {
        switch self {
        case .automatic: "Автоматически"
        case .russian: "Русский"
        case .english: "English"
        }
    }

    func candidates(preferredLanguage: String? = Locale.preferredLanguages.first) -> [Self] {
        guard self == .automatic else { return [self] }
        return preferredLanguage?.hasPrefix("en") == true ? [.english, .russian] : Self.spoken
    }
}

@MainActor
final class VoiceTranscriber {
    static func supportsDuration(_ seconds: Double) -> Bool {
        seconds > 0 && seconds <= 60
    }

    private var job: UUID?
    private var attempt: UUID?
    private var file: URL?
    private var recognizer: SFSpeechRecognizer?
    private var recognition: SFSpeechRecognitionTask?
    private var timeout: Task<Void, Never>?

    func start(file: URL, language: TranscriptLanguage, completion: @escaping (Result<String, Failure>) -> Void) {
        cancel()
        let id = UUID()
        job = id
        self.file = file
        Task { [weak self] in
            let asset = AVURLAsset(url: file)
            let duration = try? await asset.load(.duration)
            guard let self, self.job == id else { return }
            guard let seconds = duration?.seconds, seconds.isFinite, seconds > 0 else {
                self.finish(id, .failure(.recognition), completion)
                return
            }
            guard Self.supportsDuration(seconds) else {
                self.finish(id, .failure(.tooLong), completion)
                return
            }
            self.authorize(id, file: file, language: language, completion: completion)
        }
    }

    private func authorize(_ id: UUID, file: URL, language: TranscriptLanguage,
                           completion: @escaping (Result<String, Failure>) -> Void) {
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            SFSpeechRecognizer.requestAuthorization { [weak self] status in
                Task { @MainActor in
                    self?.recognize(id, file: file, language: language, status: status, completion: completion)
                }
            }
        } else {
            recognize(id, file: file, language: language, status: SFSpeechRecognizer.authorizationStatus(), completion: completion)
        }
    }

    func cancel() {
        job = nil
        attempt = nil
        timeout?.cancel()
        timeout = nil
        recognition?.cancel()
        recognition = nil
        recognizer = nil
        if let file { try? FileManager.default.removeItem(at: file) }
        file = nil
    }

    private func recognize(_ id: UUID, file: URL, language: TranscriptLanguage,
                           status: SFSpeechRecognizerAuthorizationStatus,
                           completion: @escaping (Result<String, Failure>) -> Void) {
        guard job == id else { return }
        guard status == .authorized else {
            finish(id, .failure(.permission), completion)
            return
        }
        let supported = language.candidates().compactMap { language -> SFSpeechRecognizer? in
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language.rawValue)),
                  recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else { return nil }
            return recognizer
        }
        recognizeNext(id, file: file, candidates: supported[...], best: nil, failure: .unavailable,
                      secondsPerAttempt: supported.count > 1 ? 45 : 90, completion: completion)
    }

    private func recognizeNext(_ id: UUID, file: URL, candidates: ArraySlice<SFSpeechRecognizer>,
                               best: Candidate?, failure: Failure, secondsPerAttempt: Int,
                               completion: @escaping (Result<String, Failure>) -> Void) {
        guard job == id else { return }
        guard let recognizer = candidates.first else {
            finish(id, best.map { .success($0.text) } ?? .failure(failure), completion)
            return
        }
        let nonce = UUID()
        attempt = nonce
        self.recognizer = recognizer
        let advance: (Result<Candidate, Failure>) -> Void = { [weak self] result in
            guard let self, self.job == id, self.attempt == nonce else { return }
            self.attempt = nil
            self.timeout?.cancel()
            self.recognition?.cancel()
            var best = best
            var failure = failure
            switch result {
            case .success(let candidate): best = Candidate.preferred(best, candidate)
            case .failure(let error): failure = error
            }
            self.recognizeNext(id, file: file, candidates: candidates.dropFirst(), best: best,
                               failure: failure, secondsPerAttempt: secondsPerAttempt, completion: completion)
        }

        let request = Self.localRequest(file: file)
        recognition = recognizer.recognitionTask(with: request) { result, error in
            if let result, result.isFinal {
                let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                let candidate = Candidate(text: text, confidences: result.bestTranscription.segments.map(\.confidence))
                Task { @MainActor in advance(text.isEmpty ? .failure(.empty) : .success(candidate)) }
            } else if error != nil {
                Task { @MainActor in advance(.failure(.recognition)) }
            }
        }
        timeout = Task {
            try? await Task.sleep(for: .seconds(secondsPerAttempt))
            guard !Task.isCancelled else { return }
            advance(.failure(.timeout))
        }
    }

    struct Candidate {
        let text: String
        let score: Float

        init(text: String, confidences: [Float]) {
            self.text = text
            let valid = confidences.filter { (0...1).contains($0) }
            score = valid.reduce(0, +) / Float(max(valid.count, 1))
        }

        // shortcut: confidence is a heuristic across locales; use a multilingual model if accuracy needs improvement.
        static func preferred(_ current: Self?, _ next: Self) -> Self {
            guard let current, current.score >= next.score else { return next }
            return current
        }
    }

    static func localRequest(file: URL) -> SFSpeechURLRecognitionRequest {
        let request = SFSpeechURLRecognitionRequest(url: file)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        return request
    }

    private func finish(_ id: UUID, _ result: Result<String, Failure>,
                        _ completion: (Result<String, Failure>) -> Void) {
        guard job == id else { return }
        cancel()
        completion(result)
    }

    enum Failure: LocalizedError {
        case permission, unavailable, empty, recognition, timeout, tooLong

        var errorDescription: String? {
            switch self {
            case .permission: "Разрешите Коврику распознавать речь в настройках macOS."
            case .unavailable: "Распознавание этого языка на устройстве недоступно."
            case .empty: "Речь не распознана. Проверьте язык записи."
            case .recognition: "Не удалось распознать запись. Проверьте язык и попробуйте снова."
            case .timeout: "Распознавание заняло слишком много времени."
            case .tooLong: "Локальная расшифровка доступна для голосовых до 1 минуты."
            }
        }
    }
}
