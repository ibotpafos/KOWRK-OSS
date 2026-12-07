import Foundation

@main
enum VoiceTranscriberTests {
    @MainActor
    static func main() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("kowrk-speech-test-\(UUID()).m4a")
        let request = VoiceTranscriber.localRequest(file: url)
        precondition(request.url == url)
        precondition(request.requiresOnDeviceRecognition)
        precondition(!request.shouldReportPartialResults)
        precondition(VoiceTranscriber.supportsDuration(59.9))
        precondition(VoiceTranscriber.supportsDuration(60))
        precondition(!VoiceTranscriber.supportsDuration(60.01))
        precondition(!VoiceTranscriber.supportsDuration(300))
        precondition(!VoiceTranscriber.supportsDuration(.nan))
        precondition(TranscriptLanguage.automatic.candidates(preferredLanguage: "ru-RU") == [.russian, .english])
        precondition(TranscriptLanguage.automatic.candidates(preferredLanguage: "en-US") == [.english, .russian])
        precondition(TranscriptLanguage.english.candidates(preferredLanguage: "ru-RU") == [.english])
        let russian = VoiceTranscriber.Candidate(text: "Привет", confidences: [0.9, 0.7])
        let english = VoiceTranscriber.Candidate(text: "Hello", confidences: [0.3])
        precondition(VoiceTranscriber.Candidate.preferred(russian, english).text == "Привет")
        precondition(VoiceTranscriber.Candidate.preferred(english, russian).text == "Привет")
        let tie = VoiceTranscriber.Candidate(text: "Tie", confidences: [0.3, .nan])
        precondition(VoiceTranscriber.Candidate.preferred(english, tie).text == "Hello")
        print("Speech request: on-device only, automatic locale ordering and confidence selection, final results")
    }
}
