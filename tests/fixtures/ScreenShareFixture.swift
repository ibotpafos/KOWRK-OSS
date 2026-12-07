
import os

extension WorkspaceCall {
    func exerciseScreenStopWithoutTransport() async {
        captureOptions = AudioCaptureOptions(echoCancellation: true, autoGainControl: true,
                                             noiseSuppression: true, highpassFilter: true)
        let shared = screenAudioProcessing(true)
        precondition(shared.echoCancellationMode == .software && shared.echoCancellation)
        precondition(!shared.autoGainControl && !shared.noiseSuppression && !shared.highpassFilter)
        let restored = screenAudioProcessing(false)
        precondition(restored.echoCancellationMode == .automatic && restored.echoCancellation)
        precondition(restored.autoGainControl && restored.noiseSuppression && restored.highpassFilter)

        let track = await LocalVideoTrack.createBufferTrack()
        let deliveries = OSAllocatedUnfairLock(initialState: 0)
        let capture = CallScreenCapture(capturer: track.capturer as! BufferCapturer, includesAudio: true,
                                        sendAudio: { pcm in
            precondition(pcm.frameLength == 480 && abs(pcm.floatChannelData![0][6] - 0.25) < 0.001)
            deliveries.withLock { $0 += 1 }
        }, stopped: {})
        precondition(capture.owns(track) && !capture.owns(nil), "Only the selected screen track belongs to the capture")
        let sample = makeScreenAudioTone()
        capture.forwardAudioSample(sample)
        precondition(deliveries.withLock { $0 } == 0, "Audio must stay closed before sharing")

        capture.setAudioForwarding(true)
        capture.forwardAudioSample(sample)
        precondition(deliveries.withLock { $0 } == 1, "The original tone must reach the mixer input")
        capture.setAudioForwarding(false)
        capture.forwardAudioSample(sample)
        precondition(deliveries.withLock { $0 } == 1, "The tone must stop when forwarding is paused")
        capture.setAudioForwarding(true)
        capture.forwardAudioSample(sample)
        precondition(deliveries.withLock { $0 } == 2, "The tone must resume when forwarding is enabled")

        room = Room()
        screenCapture = capture
        sharing = true
        stopSharing()
        await operation?.value
        precondition(!sharing, "Stopping screen share must clear local state without a connected room")
        capture.forwardAudioSample(sample)
        precondition(deliveries.withLock { $0 } == 2, "A late sample after stop must be dropped")
        leave()
    }

    private func makeScreenAudioTone() -> CMSampleBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
        pcm.frameLength = 480
        for frame in 0..<480 {
            pcm.floatChannelData![0][frame] = Float(sin(Double(frame) * .pi / 12)) / 4
        }
        var buffer: CMSampleBuffer?
        precondition(CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
            refcon: nil, formatDescription: format.formatDescription, sampleCount: 480,
            presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &buffer) == noErr)
        let sample = buffer!
        precondition(CMSampleBufferSetDataBufferFromAudioBufferList(
            sample, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0, bufferList: pcm.audioBufferList) == noErr)
        precondition(CMSampleBufferSetDataReady(sample) == noErr)
        return sample
    }
}
