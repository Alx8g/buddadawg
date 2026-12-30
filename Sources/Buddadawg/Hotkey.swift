import AppKit
import BarkCore
import CoreGraphics
import Foundation

/// Tap-fn dictation with a listen-only event tap:
/// - Tap fn once: start recording. Tap again: stop, transcribe, paste (no Enter).
/// - Double-tap fn while recording (two quick taps): stop, transcribe, paste AND press Enter.
/// - `autoSend` (the App's "Auto-Send" menu toggle): every stop sends — no double-tap
///   deferral, so transcription starts ~0.5 s sooner. fn presses are then suppressed for
///   one double-tap window after a finish, so a habitual second tap can't start a new
///   dictation by accident.
/// - A long press still works as push-to-talk: hold fn, release to finish.
/// - Double-tap fn within a few seconds after a paste re-sends the last dictation + Enter
///   (the App decides; the hotkey just reports the gesture via the send flag).
/// - Another key while fn is HELD cancels (fn + key is a shortcut, not dictation);
///   typing after a tap does not.
/// - macOS sometimes loses or mislabels the fn release around the Globe-key tap path.
///   While a press is logically down, a 100 Hz DispatchSourceTimer on a user-interactive
///   global queue watches the physical key independently of the main runloop. The first
///   physical-up timestamp is captured on that queue and only then marshalled back to the
///   main-thread state machine, so recorder startup time cannot turn a quick tap into a
///   hold. A long hold whose release event was missed still finishes as push-to-talk.
/// - The synthetic Globe keyDown (179) is release evidence for an observed press. If no
///   fn down edge for that tap was ever seen, it also reconstructs the complete quick tap
///   as a zero-length down+up instead of letting macOS swallow the gesture.
/// - If macOS switches the tap off it is re-enabled, and the same physical-state
///   reconciliation covers releases swallowed while the tap was disabled.
/// - Buddadawg's own synthetic keystrokes are tagged and ignored here.
final class Hotkey {
    var onStart: () -> Void = {}
    var onFinish: (Bool) -> Void = { _ in }  // send = the finishing gesture was a double-tap
    var onCancel: () -> Void = {}

    var autoSend: Bool {
        get { gesture.autoSend }
        set { gesture.autoSend = newValue }
    }
    var active: Bool { gesture.active }

    private var gesture = HotkeyGesture(
        tapMax: 0.45,
        doubleTapWindow: max(NSEvent.doubleClickInterval, 0.5)
    )
    private var tap: CFMachPort?
    private var pendingFinish: DispatchWorkItem?

    // The release monitor is deliberately independent of the main runloop. Its state is
    // owned on the main thread except for the generation/report fields, which are
    // protected by pressMonitorLock because the timer fires on a global queue.
    private var pressPollSource: DispatchSourceTimer?
    private let pressMonitorLock = NSLock()
    private var pressMonitorGeneration: UInt64 = 0
    private var pressMonitorReported = true
    private var pressMonitorSawPhysicalDown = false
    private var pressMonitorStartedAt = Date.distantPast
    private var pressMonitorDownAt = Date.distantPast
    private var pressMonitorReportedUpAt: Date?

    // Tracks which dispatched capture start owns `captureStartFailed()`, so an async
    // failure callback can never abort a newer gesture.
    private var captureGeneration: UInt64 = 0
    private var activeCaptureGeneration: UInt64 = 0

    // Event-stream evidence, all in CGEvent uptime converted to the same Date scale as
    // monotonicNow(). These timestamps are input facts; they must not be overwritten by
    // main-thread handling time.
    private var lastFnUpAt = Date.distantPast
    /// True when the latest up-like flagsChanged belonged to no accepted fn down (the
    /// completely-missed-tap case). Such a release must not suppress Globe recovery.
    private var lastFnUpWasUnmatched = false
    private var lastAcceptedFnDownAt = Date.distantPast
    private var acceptedFnDownAwaitingUp = false
    private var lastGlobeTapAt = Date.distantPast

    private static let fnKeycode: Int64 = 63
    private static let globeKeycode: Int64 = 179  // keyDown macOS synthesises for a short fn/Globe tap; long holds never emit it
    static let syntheticUserData: Int64 = 0x4244_4157  // "BDAW"

    private static let pressPollMilliseconds = 10
    /// Minimum time to wait before treating an never-observed `fnHeld() == true` as a
    /// missed quick-tap release. WindowServer can take a few milliseconds after a
    /// head-insert tap callback returns to commit `fn` into `.combinedSessionState`;
    /// 60 ms outlasts that commit delay while staying far below `tapMax` (450 ms).
    private static let watchdogUnseenDownGrace: TimeInterval = 0.06
    /// A down-like flagsChanged observed after physical fn is already up is inherently
    /// ambiguous: it may be the system's duplicate release artifact, or a real very quick
    /// tap whose down edge arrived late. The duplicate is generated with the release, so
    /// event-time ordering — not callback handling time — only needs a small guard band.
    /// Genuine taps hidden by this band are recovered by the Globe keyDown path.
    private static let phantomDuplicateDownWindow: TimeInterval = 0.06
    /// The release monitor is within one 10 ms tick of the real release, and event taps
    /// normally deliver the synthetic Globe key within another few milliseconds. 25 ms is
    /// therefore enough to recognise that a Globe key belongs to an already-reconciled
    /// release without eating a humanly possible second tap.
    private static let globeReleaseCorrelationWindow: TimeInterval = 0.025

    /// CGEvent timestamps are nanoseconds in the system-uptime domain. Anchor that domain
    /// once to wall-clock Dates. The absolute wall clock can drift, but all gesture
    /// decisions use intervals in this one consistent clock domain.
    private static let uptimeEpoch = Date().addingTimeInterval(-ProcessInfo.processInfo.systemUptime)

    private static func dateAtSystemUptime(_ uptime: TimeInterval) -> Date {
        uptimeEpoch.addingTimeInterval(uptime)
    }

    private static func monotonicNow() -> Date {
        dateAtSystemUptime(ProcessInfo.processInfo.systemUptime)
    }

    private static func eventDate(_ event: CGEvent) -> Date {
        let now = monotonicNow()
        guard event.timestamp > 0 else { return now }
        let candidate = dateAtSystemUptime(TimeInterval(event.timestamp) / 1_000_000_000)
        // Guard against clock-domain drift across macOS sleep/wake or bogus timestamps:
        // a live tap event is never seconds away from monotonicNow().
        let skew = now.timeIntervalSince(candidate)
        guard skew >= -0.25, skew <= 2.0 else { return now }
        return candidate
    }

    private static func milliseconds(_ interval: TimeInterval) -> Int {
        Int((interval * 1000).rounded())
    }

    /// Returns false if the tap couldn't be created (Accessibility permission missing).
    /// Idempotent: a second call (e.g. Onboarding's "Grant Permissions" re-requesting
    /// permissions after launch) returns true without installing a duplicate tap.
    func install() -> Bool {
        if tap != nil { return true }
        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue) | CGEventMask(1 << CGEventType.keyDown.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                          eventsOfInterest: mask, callback: { _, type, event, refcon in
            Unmanaged<Hotkey>.fromOpaque(refcon!).takeUnretainedValue().handle(type, event)
            return Unmanaged.passUnretained(event)
        }, userInfo: refcon) else { return false }
        self.tap = tap
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        return true
    }

    /// Clears the gesture-side capture ownership after the app refuses or fails to start
    /// a capture (for example because the model is not ready or `Recorder.start()` throws).
    ///
    /// This intentionally does not emit `onCancel`: no capture exists for the app to tear
    /// down. It clears the logical fn press, active flag, deferred finish work, and the
    /// physical-release monitor while preserving tap rhythm inside HotkeyGesture. Call on
    /// the main thread from the same callback path that refused the capture.
    func captureStartFailed() {
        guard gesture.active, activeCaptureGeneration == captureGeneration else { return }
        log("capture start failed; clearing hotkey gesture state")
        mutateGesture {
            $0.abortCapture()
            return []
        }
    }

    /// Direct physical key state. Unlike the Fn bit in the modifier flags, this is
    /// key-specific: arrow/function/navigation keys also carry the Fn modifier flag on
    /// modern macOS, so the flags word cannot prove that fn itself is still held.
    static func fnHeld() -> Bool {
        CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(Self.fnKeycode))
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        let keycode = event.getIntegerValueField(.keyboardEventKeycode)
        let eventAt = Self.eventDate(event)
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            log("event tap disabled by macOS (\(type == .tapDisabledByTimeout ? "timeout" : "user input")); re-enabling")
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            reconcileCurrentlyUpIfNeeded(reason: "tap re-enabled")
        case .keyDown where event.getIntegerValueField(.eventSourceUserData) == Self.syntheticUserData:
            break  // our own paste/Return keystrokes, never a cancel
        case .keyDown where keycode == Self.globeKeycode:
            // macOS emits this synthetic Globe keyDown when a short hardware fn tap is
            // released. It is never "another key" for cancellation purposes.
            handleGlobeKeyDown(at: eventAt)
        case .keyDown where keycode == Self.fnKeycode:
            break  // fn itself is not "another key"
        case .keyDown where active && gesture.fnIsDown:
            // Only while fn is physically held: fn+key is a shortcut, not dictation.
            // After a starter tap, fn is up while recording continues — typing then is
            // normal work and must not cancel.
            log("cancel keyDown: keycode \(keycode), flags \(event.flags.rawValue), userData \(event.getIntegerValueField(.eventSourceUserData))")
            mutateGesture { $0.cancelKey() }
        case .flagsChanged where keycode == Self.fnKeycode:
            handleFnFlagsChanged(event, at: eventAt)
        default:
            break
        }
    }

    private func handleFnFlagsChanged(_ event: CGEvent, at eventAt: Date) {
        let flaggedDown = event.flags.contains(.maskSecondaryFn)
        let physicallyDown = Self.fnHeld()
        let sinceUp = eventAt.timeIntervalSince(lastFnUpAt)
        let transition = FnEventInterpreter.interpret(
            flaggedDown: flaggedDown,
            physicallyDown: physicallyDown,
            logicalFnIsDown: gesture.fnIsDown,
            sinceLastFnUp: sinceUp,
            phantomDuplicateDownWindow: Self.phantomDuplicateDownWindow
        )
        switch transition {
        case .phantomDown:
            let eventLag = Self.milliseconds(Self.monotonicNow().timeIntervalSince(eventAt))
            log("suppressed phantom duplicate fn down (\(Self.milliseconds(sinceUp)) ms after fn up, event lag \(eventLag) ms)")
        case .down:
            fnDown(at: eventAt)
        case .up:
            fnUp(at: eventAt)
        }
    }

    /// The synthetic Globe tap event is the best release evidence macOS emits on the
    /// problematic short-tap path. Correlate it using event-time evidence:
    /// - if the press is logically down, this is its release;
    /// - if an unmatched fn down within tapMax already accounts for this tap, or a release
    ///   matched to such a down was reconciled one poll tick ago, the tap must not start again;
    /// - otherwise the entire quick tap was missed, so reconstruct a zero-length down+up.
    /// Zero length is safe because keyDown 179 is emitted only for short Globe taps.
    /// "Unmatched" means the accepted down is newer than the previous Globe event. A long
    /// hold that never emits a Globe event cannot stale-match a later tap: by the time the
    /// hold and even an immediate following short tap have both ended, that down is older
    /// than tapMax.
    private func handleGlobeKeyDown(at eventAt: Date) {
        if lastGlobeTapAt != .distantPast,
           abs(eventAt.timeIntervalSince(lastGlobeTapAt)) < Self.globeReleaseCorrelationWindow {
            return  // duplicate delivery of the same synthetic tap event
        }

        let downAge = eventAt.timeIntervalSince(lastAcceptedFnDownAt)
        let downAlreadySeen = lastAcceptedFnDownAt > lastGlobeTapAt
            && downAge >= 0
            && downAge <= gesture.tapMax
        let releaseAlreadyAccounted = !lastFnUpWasUnmatched
            && abs(eventAt.timeIntervalSince(lastFnUpAt)) <= Self.globeReleaseCorrelationWindow
        let eventLag = Self.milliseconds(Self.monotonicNow().timeIntervalSince(eventAt))

        // Check stale-release correlation before using the logical-down branch. Otherwise
        // a delayed Globe event belonging to the previous tap could clip a very fast next
        // press that has already started. Event timestamps make that distinction precise.
        if releaseAlreadyAccounted {
            lastGlobeTapAt = eventAt
            return
        }

        if gesture.fnIsDown {
            log("globe keyDown confirms a missed fn release (event lag \(eventLag) ms)")
            lastFnUpAt = eventAt
            lastFnUpWasUnmatched = false
            acceptedFnDownAwaitingUp = false
            lastGlobeTapAt = eventAt
            mutateGesture { $0.fnUp(at: eventAt) }
            return
        }

        guard !downAlreadySeen else {
            // The down half of this tap was already consumed logically (for example an
            // aborted capture). The Globe event is still its physical release evidence,
            // so consume it here without resurrecting the tap as a new gesture.
            lastFnUpAt = eventAt
            lastFnUpWasUnmatched = false
            acceptedFnDownAwaitingUp = false
            lastGlobeTapAt = eventAt
            return
        }

        log("globe keyDown recovered a completely missed quick fn tap (event lag \(eventLag) ms)")
        lastAcceptedFnDownAt = eventAt
        acceptedFnDownAwaitingUp = false
        lastFnUpAt = eventAt
        lastFnUpWasUnmatched = false
        lastGlobeTapAt = eventAt
        mutateGesture {
            var actions = $0.fnDown(at: eventAt)
            actions.append(contentsOf: $0.fnUp(at: eventAt))
            return actions
        }
    }

    private func fnDown(at eventAt: Date) {
        // A duplicate down while logically down is not a new press and must not replace
        // the original down timestamp used for Globe-tap correlation.
        if !gesture.fnIsDown {
            lastAcceptedFnDownAt = eventAt
            acceptedFnDownAwaitingUp = true
        }
        mutateGesture { $0.fnDown(at: eventAt) }
    }

    private func fnUp(at eventAt: Date) {
        let matchedObservedDown = acceptedFnDownAwaitingUp
        // If the watchdog already reconciled this same physical release moments ago,
        // keep it accounted for so the trailing Globe keyDown doesn't treat it as unmatched.
        let alreadyReconciled = !matchedObservedDown
            && !lastFnUpWasUnmatched
            && abs(eventAt.timeIntervalSince(lastFnUpAt)) <= Self.globeReleaseCorrelationWindow
        if !alreadyReconciled {
            lastFnUpAt = eventAt
            lastFnUpWasUnmatched = !matchedObservedDown
        }
        acceptedFnDownAwaitingUp = false
        mutateGesture { $0.fnUp(at: eventAt) }
    }

    /// Reconcile the first physical-up edge observed by the background monitor. Do not
    /// re-query fnHeld here: the edge is historical evidence, and the user may already
    /// have re-pressed fn while this block was waiting on the main queue.
    private func reconcileMissedRelease(physicalUpAt upAt: Date, generation: UInt64, reason: String) {
        pressMonitorLock.lock()
        let valid = generation == pressMonitorGeneration && pressMonitorReported
        pressMonitorLock.unlock()
        guard valid, gesture.fnIsDown else { return }

        lastFnUpAt = upAt
        lastFnUpWasUnmatched = false
        acceptedFnDownAwaitingUp = false
        let deliveryLag = Self.milliseconds(Self.monotonicNow().timeIntervalSince(upAt))
        log("\(reason): first physical fn-up detected; reconciling \(deliveryLag) ms after that edge")
        mutateGesture { $0.fnUpMissed(physicalUpAt: upAt) }
    }

    /// Last-resort reconciliation after tap re-enable. If the background monitor already
    /// captured the first physical-up edge but its main-queue block has not run yet, reuse
    /// that edge rather than this later handling time. Only when no edge exists at all does
    /// this path fall back to current physical-state detection time.
    private func reconcileCurrentlyUpIfNeeded(reason: String) {
        guard gesture.fnIsDown, !Self.fnHeld() else { return }
        pressMonitorLock.lock()
        let monitoredEdgeAt = pressMonitorReported ? pressMonitorReportedUpAt : nil
        pressMonitorLock.unlock()

        if let upAt = monitoredEdgeAt {
            lastFnUpAt = upAt
            lastFnUpWasUnmatched = false
            acceptedFnDownAwaitingUp = false
            let deliveryLag = Self.milliseconds(Self.monotonicNow().timeIntervalSince(upAt))
            log("\(reason): using the monitor's first physical fn-up edge (\(deliveryLag) ms after that edge)")
            mutateGesture { $0.fnUpMissed(physicalUpAt: upAt) }
            return
        }

        let observedAt = Self.monotonicNow()
        lastFnUpAt = observedAt
        lastFnUpWasUnmatched = false
        acceptedFnDownAwaitingUp = false
        log("\(reason): fn release was missed; no edge timestamp available, using physical-state detection time")
        mutateGesture { $0.fnUpMissed(physicalUpAt: observedAt) }
    }

    private func mutateGesture(_ body: (inout HotkeyGesture) -> [HotkeyAction]) {
        let actions = body(&gesture)
        // Monitor/timer state is synchronized immediately; callbacks are dispatched on
        // the next main-queue turn so the CGEventTap returns to WindowServer without
        // blocking on AVAudioEngine setup (avoiding tap timeouts and stale keyState).
        syncPressMonitor()
        syncPendingFinishTimer()
        guard !actions.isEmpty else { return }
        var dispatched: [(HotkeyAction, UInt64)] = []
        for action in actions {
            if case .start = action { captureGeneration &+= 1 }
            dispatched.append((action, captureGeneration))
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for (action, generation) in dispatched {
                switch action {
                case .start:
                    self.activeCaptureGeneration = generation
                    self.onStart()
                case .finish(let send):
                    self.onFinish(send)
                case .cancel:
                    self.onCancel()
                }
            }
        }
    }

    /// Poll only while fn is logically down, not for the app's whole lifetime. The timer
    /// itself lives on a user-interactive global queue so main-thread recorder startup
    /// cannot delay observation of the physical release edge.
    private func syncPressMonitor() {
        if gesture.fnIsDown {
            guard pressPollSource == nil else { return }
            let now = Self.monotonicNow()
            let downAt = lastAcceptedFnDownAt != .distantPast ? lastAcceptedFnDownAt : now
            let alreadyHeld = Self.fnHeld()
            pressMonitorLock.lock()
            pressMonitorGeneration &+= 1
            let generation = pressMonitorGeneration
            pressMonitorReported = false
            pressMonitorSawPhysicalDown = alreadyHeld
            pressMonitorStartedAt = now
            pressMonitorDownAt = downAt
            pressMonitorReportedUpAt = nil
            pressMonitorLock.unlock()

            let source = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
            source.schedule(
                deadline: .now() + .milliseconds(Self.pressPollMilliseconds),
                repeating: .milliseconds(Self.pressPollMilliseconds),
                leeway: .milliseconds(1)
            )
            source.setEventHandler { [weak self] in
                self?.pressMonitorTick(generation: generation)
            }
            pressPollSource = source
            source.resume()
        } else {
            invalidatePressMonitor()
        }
    }

    private func invalidatePressMonitor() {
        pressMonitorLock.lock()
        pressMonitorGeneration &+= 1
        pressMonitorReported = true
        pressMonitorSawPhysicalDown = false
        pressMonitorReportedUpAt = nil
        pressMonitorLock.unlock()
        pressPollSource?.cancel()
        pressPollSource = nil
    }

    private func pressMonitorTick(generation: UInt64) {
        let now = Self.monotonicNow()
        let held = Self.fnHeld()
        pressMonitorLock.lock()
        guard generation == pressMonitorGeneration, !pressMonitorReported else {
            pressMonitorLock.unlock()
            return
        }
        if held {
            pressMonitorSawPhysicalDown = true
            pressMonitorLock.unlock()
            return
        }
        // Wait through a brief grace window if keyState hasn't flipped to true yet:
        // WindowServer commits fn-down to combinedSessionState right after the event tap
        // returns. Once we have seen physical-down (or grace expires on an ultra-short tap
        // whose release event was dropped), report the physical-up edge.
        let upAt: Date
        if pressMonitorSawPhysicalDown {
            upAt = now
        } else {
            guard now.timeIntervalSince(pressMonitorStartedAt) >= Self.watchdogUnseenDownGrace else {
                pressMonitorLock.unlock()
                return
            }
            upAt = min(now, pressMonitorDownAt.addingTimeInterval(0.02))
        }
        pressMonitorReported = true
        pressMonitorReportedUpAt = upAt
        pressMonitorLock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.reconcileMissedRelease(physicalUpAt: upAt, generation: generation, reason: "watchdog")
        }
    }

    private func syncPendingFinishTimer() {
        pendingFinish?.cancel()
        pendingFinish = nil
        guard let due = gesture.pendingFinishDue else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.mutateGesture { $0.pendingFinishExpired(at: Self.monotonicNow()) }
        }
        pendingFinish = work
        let delay = max(0, due.timeIntervalSince(Self.monotonicNow()))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
