import Foundation
import KowrkCore
import LiveKit

/// RNNoise (nnnoiseless) on the microphone, in place, before WebRTC encodes it.
/// The buffer is only valid inside `audioProcessingProcess`.
final class MicDenoise: NSObject, AudioCustomProcessingDelegate, @unchecked Sendable {
    private var handle: UnsafeMutableRawPointer?
    private var ready = false

    func audioProcessingInitialize(sampleRate: Int, channels: Int) {
        ready = sampleRate == 48_000 && channels == 1
        if ready, handle == nil { handle = kowrk_denoise_new() }
    }

    func audioProcessingProcess(audioBuffer: LKAudioBuffer) {
        guard ready, let handle, audioBuffer.channels == 1, audioBuffer.frames == 480 else { return }
        _ = kowrk_denoise_process(handle, audioBuffer.rawBuffer(forChannel: 0), 480)
    }

    func audioProcessingRelease() {
        ready = false
        if let handle {
            kowrk_denoise_free(handle)
            self.handle = nil
        }
    }

    deinit {
        if let handle { kowrk_denoise_free(handle) }
    }
}