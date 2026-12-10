
import os

extension WorkspaceCall {
    func exerciseScreenStopWithoutTransport() async {
        captureOptions = AudioCaptureOptions(echoCancellation: true, autoGainControl: true,
                                             noiseSuppression: true, highpassFilter: true)
        let shared = screenAudioProcessing(true)
        precondition(shared.echoCancellationMode == .software && shared.echoCancellation)
        precondition(!shared.autoGainControl && !shared.noiseSuppression && !shared.highpassFilter)
        let restored = screenAudioProcessing(false)
        precondition(restored.echoCancellationMode == .software && restored.echoCancellation,
                     "Stopping screen audio must not reopen the platform voice processing device")
        precondition(restored.autoGainControlMode == .software && restored.noiseSuppressionMode == .software)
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

        await capture.setAudioForwarding(true)
        capture.forwardAudioSample(sample)
        precondition(deliveries.withLock { $0 } == 1, "The original tone must reach the mixer input")
        await capture.setAudioForwarding(false)
        capture.forwardAudioSample(sample)
        precondition(deliveries.withLock { $0 } == 1, "The tone must stop when forwarding is paused")
        await capture.setAudioForwarding(true)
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

        await exerciseScreenAudioWhileMixerIsBusy(track: track, sample: sample)
    }

    private func exerciseScreenAudioWhileMixerIsBusy(track: LocalVideoTrack, sample: CMSampleBuffer) async {
        let mixerEntered = OSAllocatedUnfairLock(initialState: false)
        let mixerTimedOut = OSAllocatedUnfairLock(initialState: false)
        let releaseMixer = DispatchSemaphore(value: 0)
        let capture = CallScreenCapture(capturer: track.capturer as! BufferCapturer, includesAudio: true,
                                         sendAudio: { _ in
            mixerEntered.withLock { $0 = true }
            if releaseMixer.wait(timeout: .now() + 2) == .timedOut {
                mixerTimedOut.withLock { $0 = true }
            }
        }, stopped: {})
        await capture.setAudioForwarding(true)
        nonisolated(unsafe) let input = sample
        DispatchQueue.global().async { capture.forwardAudioSample(input) }
        while !mixerEntered.withLock({ $0 }) { await Task.yield() }

        var stopping = false
        let stop = Task { @MainActor in
            stopping = true
            await capture.setAudioForwarding(false)
        }
        while !stopping { await Task.yield() }
        releaseMixer.signal()
        await stop.value
        precondition(!mixerTimedOut.withLock { $0 }, "Stopping screen audio must not block the main actor")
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
