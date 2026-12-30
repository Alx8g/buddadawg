import Foundation
import Testing
@testable import BarkCore

private func sineWave(seconds: Double, amplitude: Float, frequency: Double = 220) -> [Float] {
    let count = Int(seconds * 16_000)
    return (0..<count).map { i in
        amplitude * Float(sin(2 * .pi * frequency * Double(i) / 16_000))
    }
}

@Test func roomNoiseAndSingleKeyClickAreRejectedAsSilence() {
    // 1.5 s of steady -47 dB room hum plus one 15 ms mechanical key click at peak 0.035.
    var audio = sineWave(seconds: 1.5, amplitude: 0.006, frequency: 120)
    for i in 1200..<1440 { audio[i] = 0.035 * (i % 2 == 0 ? 1 : -1) }
    let analysis = SpeechActivity.analyze(audio)
    #expect(!analysis.hasSpeech)
}

@Test func steadyLoudFanHumWithoutModulationIsRejected() {
    let hum = sineWave(seconds: 0.8, amplitude: 0.04, frequency: 90)
    let analysis = SpeechActivity.analyze(hum)
    #expect(!analysis.hasSpeech)
}

@Test func quietSpeechAboveQuietRoomFloorPasses() {
    // Quiet room (-60 dB floor) with a 0.3 s quiet spoken phrase (~0.015 peak, ~-40 dB RMS).
    var audio = sineWave(seconds: 1.2, amplitude: 0.001, frequency: 100)
    let speech = sineWave(seconds: 0.3, amplitude: 0.015, frequency: 300)
    audio.replaceSubrange(4800..<(4800 + speech.count), with: speech)
    let analysis = SpeechActivity.analyze(audio)
    #expect(analysis.hasSpeech)
}

@Test func shortWallToWallSpokenWordPasses() {
    // 0.4 s capture where a quick "Yes" fills almost the entire clip with natural onset/decay.
    let count = 6400
    let audio: [Float] = (0..<count).map { i in
        let t = Double(i) / Double(count)
        let envelope = Float(sin(.pi * t))  // rises from 0 to 1 and falls back to 0
        return 0.08 * envelope * Float(sin(2 * .pi * 260 * Double(i) / 16_000))
    }
    let analysis = SpeechActivity.analyze(audio)
    #expect(analysis.hasSpeech)
}

@Test func lowConfidenceShortHallucinationOnWeakClipIsDropped() {
    let weak = SpeechActivity.Analysis(
        peak: 0.03, floorDB: -48, maxWindowDB: -36, dynamicRangeDB: 12,
        activeWindows: 2, loudWindows: 0, hasSpeech: true, isStrong: false
    )
    #expect(SpeechActivity.isLikelyHallucination(text: "Okay.", confidence: 0.62, analysis: weak))
    #expect(!SpeechActivity.isLikelyHallucination(text: "Okay.", confidence: 0.95, analysis: weak))
    #expect(!SpeechActivity.isLikelyHallucination(text: "Yeah fix all of that.", confidence: 0.62, analysis: weak))

    let strong = SpeechActivity.Analysis(
        peak: 0.15, floorDB: -55, maxWindowDB: -24, dynamicRangeDB: 31,
        activeWindows: 8, loudWindows: 5, hasSpeech: true, isStrong: true
    )
    #expect(!SpeechActivity.isLikelyHallucination(text: "Okay.", confidence: 0.62, analysis: strong))
}
