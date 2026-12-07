import Foundation

/// Defaults match LiveKit's built-in processing: noise suppression, echo
/// cancellation and auto gain on, RNNoise off. Change a value here to change
/// the first-run behaviour for both the call and the settings screen.
enum CallAudioDefaults {
    static let noiseSuppression = true
    static let echoCancellation = true
    static let autoGain = true
    static let highpass = false
    static let rnnoise = false
    static let outputVolume = 1.0
}