import AVFoundation
import LiveKit
import os
import ScreenCaptureKit

@MainActor
final class CallScreenCapture: NSObject, SCContentSharingPickerObserver, SCStreamOutput, SCStreamDelegate {
    private let picker = SCContentSharingPicker.shared
    private var selection: ((SCContentFilter?) -> Void)?
    private var stream: SCStream?
    private let stopped: () -> Void
    private let capturer: BufferCapturer
    private let sendAudio: @Sendable (AVAudioPCMBuffer) -> Void
    let includesAudio: Bool
    private let audioForwarding = OSAllocatedUnfairLock(initialState: false)
    private var restorePlatformVoiceProcessing = false

    init(capturer: BufferCapturer, includesAudio: Bool,
         sendAudio: @escaping @Sendable (AVAudioPCMBuffer) -> Void = { AudioManager.shared.mixer.capture(appAudio: $0) },
         stopped: @escaping () -> Void) {
        self.capturer = capturer
        self.includesAudio = includesAudio
        self.sendAudio = sendAudio
        self.stopped = stopped
    }

    func pick() async -> SCContentFilter? {
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleWindow, .singleDisplay]
        configuration.allowsChangingSelectedContent = false
        picker.defaultConfiguration = configuration
        picker.add(self)
        picker.isActive = true
        return await withCheckedContinuation { continuation in
            selection = { continuation.resume(returning: $0) }
            picker.present()
        }
    }

    func start(_ filter: SCContentFilter, fps: Int) async throws {
        let width = filter.contentRect.width * CGFloat(filter.pointPixelScale)
        let height = filter.contentRect.height * CGFloat(filter.pointPixelScale)
        guard width.isFinite, height.isFinite, width >= 2, height >= 2 else {
            throw CocoaError(.featureUnsupported)
        }
        let scale = min(1, 1920 / width, 1080 / height)
        let configuration = SCStreamConfiguration()
        configuration.width = max(2, Int(width * scale) / 2 * 2)
        configuration.height = max(2, Int(height * scale) / 2 * 2)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        configuration.queueDepth = 2
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.capturesAudio = includesAudio
        configuration.excludesCurrentProcessAudio = true
        if #available(macOS 15.2, *) { configuration.includeChildWindows = false }
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        self.stream = stream
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "kowrk.call.screen"))
        if includesAudio {
            // Apple Voice Processing I/O can prevent system audio capture.
            if AudioManager.shared.isPlatformVoiceProcessingAllowed {
                try AudioManager.shared.setPlatformVoiceProcessingAllowed(false)
                restorePlatformVoiceProcessing = true
            }
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: DispatchQueue(label: "kowrk.call.screen-audio"))
        }
        try await stream.startCapture()
    }

    func setAudioForwarding(_ enabled: Bool) {
        guard includesAudio else { return }
        audioForwarding.withLock { forwarding in
            guard forwarding != enabled else { return }
            AudioManager.shared.mixer.appVolume = enabled ? 1 : 0
            forwarding = enabled
        }
    }

    func owns(_ track: Track?) -> Bool {
        (track as? LocalVideoTrack)?.capturer === capturer
    }

    func stop() async {
        setAudioForwarding(false)
        picked(nil)
        picker.remove(self)
        picker.isActive = false
        if let stream {
            self.stream = nil
            try? await stream.stopCapture()
            try? stream.removeStreamOutput(self, type: .screen)
            if includesAudio { try? stream.removeStreamOutput(self, type: .audio) }
        }
        if restorePlatformVoiceProcessing {
            restorePlatformVoiceProcessing = false
            try? AudioManager.shared.setPlatformVoiceProcessingAllowed(true)
        }
    }

    private func picked(_ filter: SCContentFilter?) {
        let callback = selection
        selection = nil
        callback?(filter)
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor in picked(filter) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in picked(nil) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        Task { @MainActor in picked(nil) }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Task { @MainActor in
            if self.stream === stream { stopped() }
        }
    }

    nonisolated func forwardAudioSample(_ sampleBuffer: CMSampleBuffer) {
        audioForwarding.withLockUnchecked { forwarding in
            guard forwarding, sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer),
                  sampleBuffer.formatDescription != nil, sampleBuffer.numSamples > 0,
                  let pcm = sampleBuffer.toAVAudioPCMBuffer()
            else { return }
            sendAudio(pcm)
        }
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio {
            forwardAudioSample(sampleBuffer)
            return
        }
        guard type == .screen, sampleBuffer.imageBuffer != nil,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                  as? [[SCStreamFrameInfo: Any]],
              (attachments.first?[.status] as? Int) == SCFrameStatus.complete.rawValue
        else { return }
        capturer.capture(sampleBuffer)
    }
}
