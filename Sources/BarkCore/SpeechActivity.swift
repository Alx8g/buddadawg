import Foundation

/// Lightweight acoustic speech-presence gate for 16 kHz mono audio.
///
/// Prevents silent tap-tap captures (room tone + mechanical `fn`-key clicks) from
/// reaching ASR, where Bark 3.0 Clean otherwise hallucinates short fillers like
/// `"Okay."` and Auto-Send would paste + press Enter.
public enum SpeechActivity {
    public struct Analysis: Equatable, Sendable {
        public let peak: Float
        public let floorDB: Float
        public let maxWindowDB: Float
        public let dynamicRangeDB: Float
        public let activeWindows: Int
        public let loudWindows: Int
        public let hasSpeech: Bool
        /// True when sustained energy clearly exceeds background noise (not a borderline click).
        public let isStrong: Bool
    }

    /// 50 ms at 16 kHz — short enough to catch single-syllable words ("Yes"), long enough
    /// to average out sub-10 ms mechanical key-tap transients.
    private static let windowSize = 800
    private static let sampleRate = 16_000

    public static func analyze(_ samples: [Float]) -> Analysis {
        guard samples.count >= 1600 else {
            return Analysis(peak: 0, floorDB: -120, maxWindowDB: -120, dynamicRangeDB: 0,
                            activeWindows: 0, loudWindows: 0, hasSpeech: false, isStrong: false)
        }

        var peak: Float = 0
        for s in samples {
            let a = abs(s)
            if a > peak { peak = a }
        }

        var windowDBs: [Float] = []
        windowDBs.reserveCapacity(samples.count / windowSize + 1)
        var start = 0
        while start + windowSize <= samples.count {
            var sumSq: Float = 0
            for i in start..<(start + windowSize) {
                let v = samples[i]
                sumSq += v * v
            }
            let rms = (sumSq / Float(windowSize)).squareRoot()
            windowDBs.append(20 * log10(max(rms, 1e-6)))
            start += windowSize
        }
        if windowDBs.isEmpty {
            var sumSq: Float = 0
            for v in samples { sumSq += v * v }
            let rms = (sumSq / Float(samples.count)).squareRoot()
            windowDBs.append(20 * log10(max(rms, 1e-6)))
        }

        let sorted = windowDBs.sorted()
        let floorDB = sorted[Int(Double(sorted.count) * 0.1)]
        let maxWindowDB = sorted[sorted.count - 1]
        let dynamicRangeDB = maxWindowDB - floorDB

        let activeThreshold = floorDB + 12.0
        let activeWindows = windowDBs.reduce(0) { $0 + ($1 > activeThreshold ? 1 : 0) }
        let loudWindows = windowDBs.reduce(0) { $0 + ($1 > -32.0 ? 1 : 0) }

        let durationSeconds = Double(samples.count) / Double(sampleRate)
        // Normal speech rises at least 12 dB above the clip's 10th-percentile noise floor
        // for >= 100 ms (2 windows), which passes quiet whispers in a silent room while
        // rejecting mechanical key clicks and AC/fan hum. For very short wall-to-wall
        // utterances ("Yes" filling the whole clip so the 10th percentile is also speech),
        // accept >= 100 ms above -32 dB with at least 5 dB modulation (not flat room hum).
        let hasDynamicSpeech = peak >= 0.005 && activeWindows >= 2
        let hasShortLoudSpeech = durationSeconds < 1.2 && loudWindows >= 2 && dynamicRangeDB >= 5.0
        let hasSpeech = hasDynamicSpeech || hasShortLoudSpeech
        let isStrong = peak >= 0.06 || activeWindows >= 4 || loudWindows >= 3

        return Analysis(
            peak: peak,
            floorDB: floorDB,
            maxWindowDB: maxWindowDB,
            dynamicRangeDB: dynamicRangeDB,
            activeWindows: activeWindows,
            loudWindows: loudWindows,
            hasSpeech: hasSpeech,
            isStrong: isStrong
        )
    }

    /// Belt-and-suspenders post-ASR guard for low-confidence 1–2 word hallucinations
    /// (e.g. Bark 3.0 Clean emitting "Okay." at ~0.58–0.70 confidence on a bump/click).
    public static func isLikelyHallucination(text: String, confidence: Float, analysis: Analysis) -> Bool {
        guard !analysis.isStrong, confidence < 0.78 else { return false }
        let words = text.split(whereSeparator: \.isWhitespace)
        return !words.isEmpty && words.count <= 2
    }
}
