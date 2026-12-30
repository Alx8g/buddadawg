import Foundation

/// Semantic transitions produced by the fn gesture state machine. The Hotkey object owns
/// CGEvent/timers; this pure state machine owns tap/hold/double-tap decisions so they can
/// be tested without synthetic CGEvents or wall-clock sleeps.
public enum HotkeyAction: Equatable {
    case start
    case finish(Bool)  // explicitSend = user explicitly double-tapped to send (overrides app-rules)
    case cancel
}

/// Classification of a macOS `flagsChanged` event for keycode 63 (fn/Globe).
public enum FnEventTransition: Equatable, Sendable {
    case down
    case up
    case phantomDown
}

/// Pure interpretation of a macOS `flagsChanged` event for keycode 63 (fn/Globe).
///
/// Inside a session `CGEventTap` callback, `CGEventSource.keyState(.combinedSessionState, ...)`
/// often still reflects the pre-event state because WindowServer has not yet committed the
/// event. The `CGEvent`'s own `maskSecondaryFn` flag is therefore authoritative:
/// - `flaggedDown == false` is ALWAYS `.up` (pressing fn never emits a clear Fn flag).
/// - `flaggedDown == true` is `.down`, except within `phantomDuplicateDownWindow` of a
///   recent release while no press is active and the physical key is already up (suppressing
///   macOS's duplicate-down release artifact).
public enum FnEventInterpreter {
    public static func interpret(
        flaggedDown: Bool,
        physicallyDown: Bool,
        logicalFnIsDown: Bool,
        sinceLastFnUp: TimeInterval,
        phantomDuplicateDownWindow: TimeInterval = 0.06
    ) -> FnEventTransition {
        guard flaggedDown else { return .up }
        if !logicalFnIsDown, !physicallyDown, sinceLastFnUp >= 0, sinceLastFnUp < phantomDuplicateDownWindow {
            return .phantomDown
        }
        return .down
    }
}

/// Pure tap/hold gesture logic for the fn key.
///
/// All `Date` inputs are event-time values supplied by the caller, not the time at which
/// the caller happened to process an event. That distinction is important on macOS's
/// Globe-key path: the real release can be missed by the event tap and reconciled after
/// recorder startup has finished. As long as the reconciliation carries the first
/// physical-up timestamp, a quick tap remains a tap and a long hold remains push-to-talk.
public struct HotkeyGesture {
    public var autoSend = false
    public private(set) var active = false

    private var pressDownAt: Date?        // non-nil while a press is logically down
    private var presses = 0               // fn presses since recording started (1 = the starter tap)
    private var pressWasDoubleTap = false // this press's fnDown landed within doubleTapWindow of the last fnUp
    private var awaitingSecondTap = false // a stop-tap is deferred; a confirming tap turns it into send
    private var pendingFinishSend = false
    public private(set) var pendingFinishDue: Date?
    private var lastUpAt: Date?
    private var suppressUntil: Date?      // autoSend: swallow presses briefly after a finish

    public let tapMax: TimeInterval
    let doubleTapWindow: TimeInterval

    public init(autoSend: Bool = false, tapMax: TimeInterval = 0.45, doubleTapWindow: TimeInterval = 0.5) {
        self.autoSend = autoSend
        self.tapMax = tapMax
        self.doubleTapWindow = doubleTapWindow
    }

    public var fnIsDown: Bool { pressDownAt != nil }

    /// A true fn press edge. Duplicate flagsChanged events — including a release whose
    /// flags incorrectly still contain the Fn bit — are ignored while a press is down.
    /// A genuine second press can only exist after the first press has been released.
    @discardableResult
    public mutating func fnDown(at now: Date) -> [HotkeyAction] {
        guard pressDownAt == nil else { return [] }

        if !active, let until = suppressUntil {
            if now < until { return [] }  // autoSend cooldown: swallow the stray second tap
            suppressUntil = nil
        }

        let hadPendingFinish = pendingFinishDue != nil
        pendingFinishDue = nil
        pressDownAt = now
        pressWasDoubleTap = lastUpAt.map { now.timeIntervalSince($0) < doubleTapWindow } ?? false
        if active {
            presses += 1
            if hadPendingFinish { awaitingSecondTap = true }
            return []
        }
        presses = 1
        active = true
        return [.start]
    }

    /// Recovery for a missed release when the first physical-up instant is known.
    ///
    /// This intentionally uses `physicalUpAt`, not the later time at which the main
    /// thread reconciles the release. Recorder startup can occupy the main thread for
    /// hundreds of milliseconds; using reconciliation time would turn a quick tap into
    /// a false push-to-talk finish.
    @discardableResult
    public mutating func fnUpMissed(physicalUpAt upAt: Date) -> [HotkeyAction] {
        fnUp(at: upAt)
    }

    /// Conservative fallback for a missed release with no usable physical-up timestamp.
    /// The event-tap layer should pass `physicalUpAt` whenever one exists; this fallback
    /// preserves the historical behaviour of treating an unmeasurable missed release as
    /// a tap rather than risking a spurious end-of-capture.
    @discardableResult
    public mutating func fnUpMissed() -> [HotkeyAction] {
        guard active, let downAt = pressDownAt else { return [] }
        return fnUp(at: downAt.addingTimeInterval(tapMax / 2))
    }

    /// A true fn release edge. A short first release merely ends the physical
    /// starter tap and recording continues; only a held press finishes push-to-talk.
    @discardableResult
    public mutating func fnUp(at now: Date) -> [HotkeyAction] {
        guard active, let downAt = pressDownAt else { return [] }
        pressDownAt = nil
        lastUpAt = now
        let held = max(0, now.timeIntervalSince(downAt))
        if awaitingSecondTap {
            awaitingSecondTap = false
            return finishNow(send: held < tapMax, at: now)
        }
        if presses == 1 {
            // The starter tap's release does NOT stop recording (tap model). A long first
            // press is push-to-talk: its release finishes.
            if held >= tapMax { return finishNow(send: false, at: now) }
            return []
        }
        // A later press: long hold = plain stop; short tap = stop candidate, deferred so a
        // confirming tap (double-tap) can still turn it into paste+Enter — unless autoSend,
        // where every stop finishes immediately and App decides Enter via autoSend + AppRules.
        if held >= tapMax {
            return finishNow(send: false, at: now)
        } else if autoSend {
            return finishNow(send: false, at: now)
        } else {
            pendingFinishSend = pressWasDoubleTap
            pendingFinishDue = now.addingTimeInterval(doubleTapWindow)
            return []
        }
    }

    /// The deferred stop-tap expired without a confirming tap.
    @discardableResult
    public mutating func pendingFinishExpired(at now: Date) -> [HotkeyAction] {
        guard let due = pendingFinishDue, now >= due else { return [] }
        pendingFinishDue = nil
        guard active else { return [] }
        let send = pendingFinishSend
        return finishNow(send: send, at: now)
    }

    /// Abandons the in-flight capture gesture after the app refused or failed to start
    /// the corresponding capture. This clears active/press/deferred-finish state, but
    /// deliberately preserves input timing history (`lastUpAt` and the autoSend cooldown).
    public mutating func abortCapture() {
        clearPressState()
    }

    /// Another key while fn is physically held means fn+key is a shortcut, not dictation.
    /// Typing after a starter tap does not cancel because pressDownAt is nil by then.
    @discardableResult
    public mutating func cancelKey() -> [HotkeyAction] {
        guard active, pressDownAt != nil else { return [] }
        clearPressState()
        return [.cancel]
    }

    private mutating func finishNow(send: Bool, at now: Date) -> [HotkeyAction] {
        clearPressState()
        if autoSend { suppressUntil = now.addingTimeInterval(doubleTapWindow) }
        return [.finish(send)]
    }

    private mutating func clearPressState() {
        pendingFinishDue = nil
        pendingFinishSend = false
        awaitingSecondTap = false
        pressDownAt = nil
        pressWasDoubleTap = false
        presses = 0
        active = false
    }
}
