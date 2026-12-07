import Foundation

struct VoiceWaveform: Codable {
    let duration_ms: Int
    let samples: [UInt8]

    var durationLabel: String {
        let seconds = max(0, duration_ms / 1000)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    static func recording(_ levels: [UInt8], seconds: TimeInterval) -> Self {
        let buckets = min(64, levels.count)
        let samples = (0..<buckets).map { index in
            let start = index * levels.count / buckets
            let end = (index + 1) * levels.count / buckets
            return levels[start..<end].max() ?? 0
        }
        return Self(duration_ms: max(1, min(300_000, Int((seconds * 1000).rounded()))),
                    samples: samples.isEmpty ? [0] : samples)
    }
}
