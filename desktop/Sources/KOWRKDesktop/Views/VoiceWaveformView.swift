import SwiftUI

struct VoiceWaveformBars: View {
    let samples: [UInt8]
    var progress: Double = 0
    var live = false

    var body: some View {
        Canvas { context, size in
            let step = live ? max(3.5, size.width / 64) : size.width / CGFloat(max(1, samples.count))
            let count = max(0, Int(size.width / max(1, step)))
            let visible = live ? samples.suffix(count) : samples[...]
            let barWidth = min(3, step * 0.6)
            var played = Path()
            var remaining = Path()
            for (index, level) in visible.enumerated() {
                let height = 2 + CGFloat(level) / 255 * max(0, size.height - 2)
                let bar = CGRect(x: CGFloat(index) * step + (step - barWidth) / 2,
                                 y: (size.height - height) / 2, width: barWidth, height: height)
                let radius = CGSize(width: barWidth / 2, height: barWidth / 2)
                if live || Double(index) < progress * Double(visible.count) {
                    played.addRoundedRect(in: bar, cornerSize: radius)
                } else {
                    remaining.addRoundedRect(in: bar, cornerSize: radius)
                }
            }
            context.fill(remaining, with: .color(.secondary.opacity(0.68)))
            context.fill(played, with: .color(WorkspaceTheme.accent))
        }
        .frame(height: 23)
        .accessibilityHidden(true)
    }
}

struct PlaybackWaveform: View {
    let waveform: VoiceWaveform
    let playback: VoicePlayback
    let playing: Bool

    var body: some View {
        if playing {
            TimelineView(.animation(minimumInterval: 0.05)) { _ in
                VoiceWaveformBars(samples: waveform.samples, progress: playback.progress)
            }
        } else {
            VoiceWaveformBars(samples: waveform.samples)
        }
    }
}

struct RecordingWaveform: View {
    let recorder: VoiceRecorder

    var body: some View {
        VoiceWaveformBars(samples: recorder.liveLevels, live: true)
            .frame(maxWidth: .infinity, minHeight: 36)
            .accessibilityIdentifier("recording-waveform")
    }
}
