import AVFoundation
import CoreAudio

/// Captures the default mic as 16 kHz mono floats while recording, and exposes a live level for the overlay.
/// A fresh AVAudioEngine is built for every dictation so a wedged input route can never poison
/// the next recording (the old shared engine could end up capturing zero samples until relaunch).
final class Recorder {
    struct Stats {
        var buffers = 0
        var samples = 0
        var clampedSamples = 0   // samples outside -1...1, clamped before they reach the model
        var convertErrors = 0
        var peak: Float = 0
    }

    // lifecycleLock serializes start/stop/route-restart and is the only lock that touches AVAudioEngine.
    // stateLock protects all other mutable state in short critical sections. It is never held while
    // calling into AVAudioEngine, so a slow engine operation can't block the realtime tap behind it.
    private let lifecycleLock = NSLock()
    private let stateLock = NSLock()

    private var engine = AVAudioEngine()  // lifecycleLock only
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private var configurationObserver: NSObjectProtocol?

    // Everything below is protected by stateLock. The generation invalidates callbacks from an old
    // engine (or a failed start) that were already in flight when the lifecycle moved on.
    private var samples: [Float] = []
    private var stats = Stats()
    private var activeGeneration: UInt64 = 0
    private var acceptingAudio = false
    private var _isRecording = false
    private var _level: Float = 0
    private var noiseFloor: Float = -60  // dB; learned background noise (fans, hum) so only your voice moves the overlay
    private var freshPress = false       // the first buffer after fn goes down is usually just the room, so it seeds the floor
    private var startedAt: Date?
    private var _lastStats = Stats()
    private var _lastHeldSeconds: Double = 0
    private var _lastVoiceActivityAt: Date?

    var isRecording: Bool { stateLock.withLock { _isRecording } }
    /// 0...1, smoothed RMS of the latest buffer; read from the main thread for animation.
    var level: Float { stateLock.withLock { _level } }
    var lastStats: Stats { stateLock.withLock { _lastStats } }
    var lastHeldSeconds: Double { stateLock.withLock { _lastHeldSeconds } }

    /// Whether sound clearly above the adaptive room-noise floor occurred recently.
    /// Used only for cosmetic partial-preview gating; final transcription still uses all audio.
    func hasRecentVoiceActivity(within seconds: TimeInterval = 2, now: Date = Date()) -> Bool {
        stateLock.withLock {
            guard let lastVoiceActivityAt = _lastVoiceActivityAt else { return false }
            return now.timeIntervalSince(lastVoiceActivityAt) <= seconds
        }
    }

    init() {
        // The engine stops itself when the audio route changes; restart it so an in-flight
        // dictation survives a device switch instead of recording silence. Engine work is
        // moved off Core Audio's notification queue, which must not be blocked or torn down.
        configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] note in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.restartAfterConfigurationChange(note)
            }
        }
    }

    deinit {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
    }

    func start() throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        // Starting an already-running recorder must not replace its engine underneath the
        // active tap. The desired end state — recording — is already true, so make it a no-op.
        guard !isRecording else {
            log("recorder start ignored: already recording")
            return
        }

        // A start attempt supersedes the previous recording even if validation below fails.
        // Clearing the public result state here keeps a later finish/cancel from observing
        // stale stats or a stale held duration from an older dictation.
        let generation = stateLock.withLock { () -> UInt64 in
            activeGeneration &+= 1
            samples.removeAll(keepingCapacity: true)
            stats = Stats()
            _level = 0
            freshPress = true
            startedAt = nil
            acceptingAudio = false
            _lastStats = Stats()
            _lastHeldSeconds = 0
            _lastVoiceActivityAt = nil
            return activeGeneration
        }

        // Keep the fresh-engine-per-dictation design: build and validate the new engine first,
        // and only publish it after it has started successfully.
        let newEngine = AVAudioEngine()
        let input = newEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "Buddadawg", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "No audio input available"])
        }
        guard let converter = AVAudioConverter(from: format, to: target) else {
            throw NSError(domain: "Buddadawg", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Could not convert mic format \(format)"])
        }
        log("recorder start: \(Self.defaultInputDeviceName()), \(format.channelCount)ch @ \(Int(format.sampleRate)) Hz")

        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.append(buffer, generation: generation, converter: converter)
        }
        newEngine.prepare()

        // Accept callbacks just before start so the first buffer cannot be dropped merely
        // because the render thread woke up before start() returned.
        stateLock.withLock { acceptingAudio = true }
        do {
            try newEngine.start()
        } catch {
            // A failed start must not leave a half-installed tap or a generation that can
            // still append into the next recording. Drop whatever the transient engine produced.
            input.removeTap(onBus: 0)
            newEngine.stop()
            stateLock.withLock {
                acceptingAudio = false
                activeGeneration &+= 1
                samples.removeAll(keepingCapacity: true)
                stats = Stats()
                _level = 0
                freshPress = false
                startedAt = nil
                _isRecording = false
            }
            throw error
        }

        engine = newEngine
        stateLock.withLock {
            startedAt = Date()
            _isRecording = true
        }
    }

    /// Copies only the trailing `maxSamples` captured so far, avoiding multi-megabyte
    /// full-buffer copies during long dictations while the live preview HUD only needs
    /// the newest few seconds.
    func tailSnapshot(maxSamples: Int) -> (samples: [Float], totalSamples: Int) {
        let published = stateLock.withLock { samples }
        let total = published.count
        guard total > 0, maxSamples > 0 else { return ([], total) }
        let count = min(total, maxSamples)
        let start = total - count
        return (published.withUnsafeBufferPointer { Array($0[start..<total]) }, total)
    }

    /// Copy of everything captured so far — for callers that need the complete capture.
    func snapshot() -> [Float] {
        // Publishing the array value under the lock is O(1). Force the element copy here,
        // outside the critical section; copy-on-write keeps that published value immutable
        // if the audio thread appends while the copy is running.
        let published = stateLock.withLock { samples }
        return published.withUnsafeBufferPointer { Array($0) }
    }

    /// Stops the mic and returns everything captured since `start`.
    func stop() -> [Float] {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        // Invalidate the generation before touching the engine. A tap callback that commits
        // before this point is included; one that was still converting is dropped rather than
        // racing in after the returned snapshot. Check + append use the same stateLock, so
        // there is no interleaving that can mutate samples after they are copied below.
        let wasRecording = stateLock.withLock { () -> Bool in
            guard _isRecording else { return false }
            _isRecording = false
            _level = 0
            acceptingAudio = false
            activeGeneration &+= 1
            _lastHeldSeconds = startedAt.map { Date().timeIntervalSince($0) } ?? 0
            startedAt = nil
            return true
        }
        guard wasRecording else { return [] }

        engine.inputNode.removeTap(onBus: 0)
        engine.stop()

        return stateLock.withLock {
            _lastStats = stats
            return samples
        }
    }

    private func append(_ buffer: AVAudioPCMBuffer, generation: UInt64, converter: AVAudioConverter) {
        func generationIsActive() -> Bool {
            stateLock.withLock { acceptingAudio && activeGeneration == generation }
        }
        guard generationIsActive() else { return }

        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var fed = false
        var convError: NSError?
        let conversionStatus = converter.convert(to: out, error: &convError) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }

        // A converter error means the output buffer is not trustworthy. Count it and drop
        // this buffer instead of feeding zeros/garbage to the model. Logging is still limited
        // to the first error in a recording. InputRanDry is normal here: each tap supplies
        // one finite buffer, then reports noDataNow.
        if conversionStatus == .error || convError != nil {
            let description = convError?.localizedDescription ?? "unknown conversion error"
            let firstError = stateLock.withLock { () -> Bool in
                guard acceptingAudio, activeGeneration == generation else { return false }
                stats.buffers += 1
                stats.convertErrors += 1
                return stats.convertErrors == 1
            }
            if firstError { log("converter error: \(description)") }
            return
        }
        guard out.frameLength > 0, let channelData = out.floatChannelData else { return }

        let raw = UnsafeBufferPointer(start: channelData[0], count: Int(out.frameLength))
        var clamped = 0
        var peak: Float = 0
        let chunk = raw.map { v -> Float in
            peak = max(peak, abs(v))
            if v > 1 || v < -1 { clamped += 1 }
            return min(max(v, -1), 1)
        }
        let rms = (chunk.reduce(0) { $0 + $1 * $1 } / Float(max(chunk.count, 1))).squareRoot()
        // Loudness in decibels, mapped -55 dB (room tone) ... -15 dB (loud speech) onto 0...1, so normal talking already
        // moves the overlay a lot; raw RMS barely registers for speech.
        let db = 20 * log10(max(rms, 1e-6))

        // Conversion and the per-buffer allocation/map above stay outside the lock. The realtime
        // callback only locks long enough to update the noise-floor state and append the chunk.
        stateLock.withLock {
            guard acceptingAudio, activeGeneration == generation else { return }
            // Track the background noise floor: drop to quiet moments quickly, creep up slowly (~1 dB/s at 46 buffers/s)
            // so speech itself doesn't raise it. Only sound clearly above the floor counts, with a soft ramp, not a cut-off.
            if freshPress { noiseFloor = db; freshPress = false }
            noiseFloor = db < noiseFloor ? noiseFloor + (db - noiseFloor) * 0.3 : noiseFloor + 0.02
            let above = db - (noiseFloor + 6)
            _level = _level * 0.6 + min(max(above / 30, 0), 1) * 0.4
            // The overlay level is deliberately smoothed, but preview gating needs the
            // last actual voice-like buffer. Require a clear margin over the adaptive
            // floor so steady fans/hum do not count as speech.
            if above > 4 { _lastVoiceActivityAt = Date() }
            samples.append(contentsOf: chunk)
            stats.buffers += 1
            stats.samples += chunk.count
            stats.clampedSamples += clamped
            stats.peak = max(stats.peak, peak)
        }
    }

    private func restartAfterConfigurationChange(_ notification: Notification) {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        guard isRecording else { return }
        // Notifications are observed for all engines because the active engine is replaced on
        // every dictation. Ignore a late notification from a prior engine.
        if let changedEngine = notification.object as? AVAudioEngine, changedEngine !== engine { return }
        guard !engine.isRunning else { return }

        log("audio configuration changed mid-recording; restarting engine")
        do {
            try engine.start()
        } catch {
            // Keep isRecording true: start failure here does not make the tap/lifecycle state
            // invalid, and stop() still owns cleanup. The failure is visible as missing audio.
            log("engine restart failed: \(error.localizedDescription)")
        }
    }

    private static func defaultInputDeviceName() -> String {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr else {
            return "unknown input"
        }
        var name: CFString = "" as CFString
        size = UInt32(MemoryLayout<CFString>.size)
        address.mSelector = kAudioObjectPropertyName
        let status = withUnsafeMutablePointer(to: &name) {
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, $0)
        }
        return status == noErr ? (name as String) : "unknown input"
    }
}
