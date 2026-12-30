import Foundation
import Testing
import BarkCore

private let gestureEpoch = Date(timeIntervalSince1970: 1_000)
private func at(_ seconds: TimeInterval) -> Date { gestureEpoch.addingTimeInterval(seconds) }

@Test func quickStarterTapKeepsRecordingAfterRelease() {
    var gesture = HotkeyGesture(autoSend: true)
    #expect(gesture.fnDown(at: at(0)) == [.start])
    #expect(gesture.fnUp(at: at(0.12)) == [])
    #expect(gesture.active)
    #expect(!gesture.fnIsDown)
}

@Test func duplicateDownWhilePressIsDownDoesNotBecomeAStopPress() {
    // Regression for the macOS Globe path: a release can arrive with the Fn flag still
    // set, looking like another down. It must not increment the press count; when the
    // physical release is reconciled, a short first tap still means "keep recording".
    var gesture = HotkeyGesture(autoSend: true)
    #expect(gesture.fnDown(at: at(0)) == [.start])
    #expect(gesture.fnDown(at: at(0.11)) == [])
    #expect(gesture.fnUp(at: at(0.16)) == [])
    #expect(gesture.active)

    #expect(gesture.fnDown(at: at(1.0)) == [])
    #expect(gesture.fnUp(at: at(1.1)) == [.finish(false)])
    #expect(!gesture.active)
}

@Test func longFirstPressIsPushToTalk() {
    var gesture = HotkeyGesture(autoSend: true)
    #expect(gesture.fnDown(at: at(0)) == [.start])
    #expect(gesture.fnUp(at: at(0.6)) == [.finish(false)])
    #expect(!gesture.active)
}

@Test func tapThenTapStopsImmediatelyWithAutoSendSoAppRulesCanDecideEnter() {
    // With autoSend on, a single stop-tap finishes immediately without double-tap deferral
    // and reports explicitSend=false so AppRules.allowsSend() governs automatic Enter
    // (and quiet dictations aren't mistaken for an explicit silent double-tap send).
    var gesture = HotkeyGesture(autoSend: true)
    _ = gesture.fnDown(at: at(0))
    _ = gesture.fnUp(at: at(0.1))
    #expect(gesture.fnDown(at: at(1)) == [])
    #expect(gesture.fnUp(at: at(1.1)) == [.finish(false)])
}

@Test func deferredStopCanExpireAsPlainPaste() {
    var gesture = HotkeyGesture(autoSend: false, doubleTapWindow: 0.5)
    _ = gesture.fnDown(at: at(0))
    _ = gesture.fnUp(at: at(0.1))
    _ = gesture.fnDown(at: at(1))
    #expect(gesture.fnUp(at: at(1.1)) == [])
    #expect(gesture.pendingFinishDue == at(1.6))
    #expect(gesture.pendingFinishExpired(at: at(1.59)) == [])
    #expect(gesture.pendingFinishExpired(at: at(1.6)) == [.finish(false)])
}

@Test func confirmingSecondTapSendsDeferredStop() {
    var gesture = HotkeyGesture(autoSend: false, doubleTapWindow: 0.5)
    _ = gesture.fnDown(at: at(0))
    _ = gesture.fnUp(at: at(0.1))
    _ = gesture.fnDown(at: at(1))
    _ = gesture.fnUp(at: at(1.1))
    #expect(gesture.pendingFinishDue == at(1.6))

    #expect(gesture.fnDown(at: at(1.25)) == [])
    #expect(gesture.pendingFinishDue == nil)
    #expect(gesture.fnUp(at: at(1.35)) == [.finish(true)])
}

@Test func rapidThirdTapRespectsAutoSendCooldownThenStartsNormalDictation() {
    var gesture = HotkeyGesture(autoSend: true, doubleTapWindow: 0.5)
    #expect(gesture.fnDown(at: at(0)) == [.start])
    _ = gesture.fnUp(at: at(0.08))
    _ = gesture.fnDown(at: at(0.22))
    #expect(gesture.fnUp(at: at(0.3)) == [.finish(false)])

    // Inside the auto-send cooldown, a stray third tap is swallowed rather than
    // entering any alternate mode or starting a recording early.
    #expect(gesture.fnDown(at: at(0.48)) == [])
    #expect(!gesture.active)

    // Once the cooldown expires, the next tap starts normal dictation.
    #expect(gesture.fnDown(at: at(0.85)) == [.start])
    #expect(gesture.active)
}

@Test func typingAfterStarterTapDoesNotCancelButKeyWhileHeldDoes() {
    var gesture = HotkeyGesture(autoSend: true)
    _ = gesture.fnDown(at: at(0))
    _ = gesture.fnUp(at: at(0.1))
    #expect(gesture.cancelKey() == [])
    #expect(gesture.active)

    _ = gesture.fnDown(at: at(1))
    #expect(gesture.cancelKey() == [.cancel])
    #expect(!gesture.active)
}

@Test func shortMissedReleaseKeepsRecordingFromPhysicalUpTime() {
    // Models a release physically occurring at 0.42 s but reconciled only after a slow
    // recorder start. The state machine receives the physical-up timestamp; using the
    // much later reconciliation time would cross tapMax and falsely finish push-to-talk.
    var gesture = HotkeyGesture(autoSend: true, tapMax: 0.45)
    #expect(gesture.fnDown(at: at(0)) == [.start])
    #expect(gesture.fnUpMissed(physicalUpAt: at(0.42)) == [])
    #expect(gesture.active)
    #expect(!gesture.fnIsDown)
}

@Test func longMissedReleaseStillFinishesPushToTalk() {
    var gesture = HotkeyGesture(autoSend: true, tapMax: 0.45)
    #expect(gesture.fnDown(at: at(0)) == [.start])
    #expect(gesture.fnUpMissed(physicalUpAt: at(0.8)) == [.finish(false)])
    #expect(!gesture.active)
}

@Test func abortCaptureClearsActivePressAndIgnoresTheRelease() {
    var gesture = HotkeyGesture(autoSend: true)
    #expect(gesture.fnDown(at: at(0)) == [.start])
    gesture.abortCapture()
    #expect(!gesture.active)
    #expect(!gesture.fnIsDown)
    #expect(gesture.fnUp(at: at(0.1)) == [])
}

@Test func abortCaptureCancelsDeferredFinish() {
    var gesture = HotkeyGesture(autoSend: false, doubleTapWindow: 0.5)
    _ = gesture.fnDown(at: at(0))
    _ = gesture.fnUp(at: at(0.1))
    _ = gesture.fnDown(at: at(1))
    #expect(gesture.fnUp(at: at(1.1)) == [])
    #expect(gesture.pendingFinishDue == at(1.6))

    gesture.abortCapture()
    #expect(!gesture.active)
    #expect(!gesture.fnIsDown)
    #expect(gesture.pendingFinishDue == nil)
    #expect(gesture.pendingFinishExpired(at: at(1.6)) == [])
}

@Test func abortCapturePreservesAutoSendCooldown() {
    var gesture = HotkeyGesture(autoSend: true, doubleTapWindow: 0.5)
    #expect(gesture.fnDown(at: at(0)) == [.start])
    #expect(gesture.fnUp(at: at(0.08)) == [])
    #expect(gesture.fnDown(at: at(0.22)) == [])
    #expect(gesture.fnUp(at: at(0.3)) == [.finish(false)])

    gesture.abortCapture()
    #expect(gesture.fnDown(at: at(0.48)) == [])
    #expect(gesture.fnDown(at: at(0.85)) == [.start])
}

@Test func missedReleaseFallbackWithoutPhysicalTimeRemainsAConservativeTap() {
    var gesture = HotkeyGesture(autoSend: true, tapMax: 0.45)
    #expect(gesture.fnDown(at: at(0)) == [.start])
    #expect(gesture.fnUpMissed() == [])
    #expect(gesture.active)
}

@Test func fnFlagsChangedDownWithStalePreEventKeyStateIsStillDown() {
    // Inside a session event tap, CGEventSource.keyState still reflects the pre-event
    // state (false on fn-down). A clear maskSecondaryFn=true outside the phantom window
    // must be classified as .down.
    #expect(FnEventInterpreter.interpret(
        flaggedDown: true,
        physicallyDown: false,
        logicalFnIsDown: false,
        sinceLastFnUp: 5.0
    ) == .down)
}

@Test func fnFlagsChangedUpWithStalePreEventKeyStateNeverBecomesSecondDown() {
    // Regression for the 0 ms bounce bug: inside a session event tap on fn-up,
    // flaggedDown is false while pre-event keyState is still true. Whether or not the
    // watchdog already reconciled press #1, flaggedDown=false must ALWAYS be .up.
    #expect(FnEventInterpreter.interpret(
        flaggedDown: false,
        physicallyDown: true,
        logicalFnIsDown: true,
        sinceLastFnUp: 5.0
    ) == .up)
    #expect(FnEventInterpreter.interpret(
        flaggedDown: false,
        physicallyDown: true,
        logicalFnIsDown: false,
        sinceLastFnUp: 0.04
    ) == .up)
}

@Test func phantomDuplicateDownRightAfterReleaseIsSuppressedButFastSecondTapPasses() {
    #expect(FnEventInterpreter.interpret(
        flaggedDown: true,
        physicallyDown: false,
        logicalFnIsDown: false,
        sinceLastFnUp: 0.015
    ) == .phantomDown)
    #expect(FnEventInterpreter.interpret(
        flaggedDown: true,
        physicallyDown: false,
        logicalFnIsDown: false,
        sinceLastFnUp: 0.12
    ) == .down)
}
