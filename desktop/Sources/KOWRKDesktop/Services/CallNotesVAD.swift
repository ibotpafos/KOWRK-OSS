import AVFoundation
import KowrkCore

/// Called only by a single CallAudioFile writer queue; independent from live microphone denoising.
final class CallNotesVAD {
    private let detector = kowrk_denoise_new()
    private var frame = [Float](repeating: 0, count: 480)
    private var used = 0
    private var previous = false
    private var converter: AVAudioConverter?
    private let mono = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!

    func containsSpeech(_ source: AVAudioPCMBuffer) -> Bool {
        guard let detector else { return true }
        let input: AVAudioPCMBuffer
        if source.format.sampleRate == 48_000, source.format.channelCount == 1,
           source.int16ChannelData != nil || source.floatChannelData != nil {
            input = source
        } else {
            guard let converted = convert(source) else { return true }
            input = converted
        }
        let int = input.int16ChannelData?[0]
        let float = input.floatChannelData?[0]
        guard int != nil || float != nil else { return true }
        var found = false
        var evaluated = false
        for index in 0..<Int(input.frameLength) {
            if let int {
                frame[used] = Float(int[index])
            } else if let float {
                let value = float[index]
                frame[used] = value.isFinite ? min(32767, max(-32768, value * 32768)) : 0
            }
            used += 1
            if used == frame.count {
                let score = frame.withUnsafeBufferPointer {
                    kowrk_vad_probability(detector, $0.baseAddress, $0.count)
                }
                previous = !score.isFinite || score < 0 || score >= 0.55
                found = found || previous
                evaluated = true
                used = 0
            }
        }
        return evaluated ? found : previous
    }

    private func convert(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if converter?.inputFormat != source.format { converter = AVAudioConverter(from: source.format, to: mono) }
        let capacity = AVAudioFrameCount(ceil(Double(source.frameLength) * 48_000 / source.format.sampleRate)) + 32
        guard let converter, let output = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if fed {
                state.pointee = .noDataNow
                return nil
            }
            fed = true
            state.pointee = .haveData
            return source
        }
        guard status != .error, error == nil else { return nil }
        return output
    }

    deinit {
        if let detector { kowrk_denoise_free(detector) }
    }
}
