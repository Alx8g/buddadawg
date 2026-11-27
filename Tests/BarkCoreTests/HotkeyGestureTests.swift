import Foundation
import Testing
import BarkCore

private let gestureEpoch = Date(timeIntervalSince1970: 1_000)
private func at(_ seconds: TimeInterval) -> Date { gestureEpoch.addingTimeInterval(seconds) }

@Test func quickStarterTapKeepsRecordingAfterRelease() {
    var gesture = HotkeyGesture(autoSend: true)
    #expect(gesture.fnDown(at: at(0), controlHeld: false) == [.start])
    #expect(gesture.fnUp(at: at(0.12)) == [])
    #expect(gesture.active)
    #expect(!gesture.fnIsDown)
}

@Test func duplicateDownWhilePressIsDownDoesNotBecomeAStopPress() {
    // Regression for the macOS Globe path: a release can arrive with the Fn flag still
    // set, looking like another down. It must not increment the press count; when the
    // physical release is reconciled, a short first tap still means "keep recording".
    var gesture = HotkeyGesture(autoSend: true)
    #expect(gesture.fnDown(at: at(0), controlHeld: false) == [.start])
    #expect(gesture.fnDown(at: at(0.11), controlHeld: false) == [])
    #expect(gesture.fnUp(at: at(0.16)) == [])
    #expect(gesture.active)

    #expect(gesture.fnDown(at: at(1.0), controlHeld: false) == [])
    #expect(gesture.fnUp(at: at(1.1)) == [.finish(true)])
    #expect(!gesture.active)
}

@Test func longFirstPressIsPushToTalk() {
    var gesture = HotkeyGesture(autoSend: true)
    #expect(gesture.fnDown(at: at(0), controlHeld: false) == [.start])
    #expect(gesture.fnUp(at: at(0.6)) == [.finish(false)])
    #expect(!gesture.active)
}

@Test func tapThenTapStopsAndSendsWithAutoSend() {
    var gesture = HotkeyGesture(autoSend: true)
    _ = gesture.fnDown(at: at(0), controlHeld: false)
    _ = gesture.fnUp(at: at(0.1))
    #expect(gesture.fnDown(at: at(1), controlHeld: false) == [])
    #expect(gesture.fnUp(at: at(1.1)) == [.finish(true)])
}

@Test func deferredStopCanExpireAsPlainPaste() {
    var gesture = HotkeyGesture(autoSend: false, doubleTapWindow: 0.5)
    _ = gesture.fnDown(at: at(0), controlHeld: false)
    _ = gesture.fnUp(at: at(0.1))
    _ = gesture.fnDown(at: at(1), controlHeld: false)
    #expect(gesture.fnUp(at: at(1.1)) == [])
    #expect(gesture.pendingFinishDue == at(1.6))
    #expect(gesture.pendingFinishExpired(at: at(1.59)) == [])
    #expect(gesture.pendingFinishExpired(at: at(1.6)) == [.finish(false)])
}

@Test func confirmingSecondTapSendsDeferredStop() {
    var gesture = HotkeyGesture(autoSend: false, doubleTapWindow: 0.5)
    _ = gesture.fnDown(at: at(0), controlHeld: false)
    _ = gesture.fnUp(at: at(0.1))
    _ = gesture.fnDown(at: at(1), controlHeld: false)
    _ = gesture.fnUp(at: at(1.1))
    #expect(gesture.pendingFinishDue == at(1.6))

    #expect(gesture.fnDown(at: at(1.25), controlHeld: false) == [])
    #expect(gesture.pendingFinishDue == nil)
    #expect(gesture.fnUp(at: at(1.35)) == [.finish(true)])
}

@Test func threeQuickTapsBecomeSmartDictationGesture() {
    var gesture = HotkeyGesture(autoSend: true)
    #expect(gesture.fnDown(at: at(0), controlHeld: false) == [.start])
    _ = gesture.fnUp(at: at(0.08))
    _ = gesture.fnDown(at: at(0.22), controlHeld: false)
    #expect(gesture.fnUp(at: at(0.3)) == [.finish(true)])
    // This press is inside the auto-send cooldown, but the tap rhythm must win.
    #expect(gesture.fnDown(at: at(0.48), controlHeld: false) == [.tripleTap])
    #expect(gesture.active)
}

@Test func controlChordStartsSmartDictation() {
    var gesture = HotkeyGesture(autoSend: true)
    #expect(gesture.fnDown(at: at(0), controlHeld: true) == [.chord])
}

@Test func controlJoiningHeldFnEngagesSmartDictation() {
    var gesture = HotkeyGesture(autoSend: true)
    _ = gesture.fnDown(at: at(0), controlHeld: false)
    #expect(gesture.controlDown(at: at(0.2)) == [.chordEngaged])
}

@Test func typingAfterStarterTapDoesNotCancelButKeyWhileHeldDoes() {
    var gesture = HotkeyGesture(autoSend: true)
    _ = gesture.fnDown(at: at(0), controlHeld: false)
    _ = gesture.fnUp(at: at(0.1))
    #expect(gesture.cancelKey() == [])
    #expect(gesture.active)

    _ = gesture.fnDown(at: at(1), controlHeld: false)
    #expect(gesture.cancelKey() == [.cancel])
    #expect(!gesture.active)
}

@Test func externalCapturePressFinishesWithoutStarting() {
    var gesture = HotkeyGesture(autoSend: true)
    gesture.externalCapture = true
    #expect(gesture.fnDown(at: at(0), controlHeld: false) == [])
    #expect(gesture.active)
    #expect(gesture.fnUp(at: at(0.1)) == [.finish(true)])
}

@Test func shortMissedReleaseKeepsRecordingFromPhysicalUpTime() {
    // Models a release physically occurring at 0.42 s but reconciled only after a slow
    // recorder start. The state machine receives the physical-up timestamp; using the
    // much later reconciliation time would cross tapMax and falsely finish push-to-talk.
    var gesture = HotkeyGesture(autoSend: true, tapMax: 0.45)
    #expect(gesture.fnDown(at: at(0), controlHeld: false) == [.start])
    #expect(gesture.fnUpMissed(physicalUpAt: at(0.42)) == [])
    #expect(gesture.active)
    #expect(!gesture.fnIsDown)
}

@Test func longMissedReleaseStillFinishesPushToTalk() {
    var gesture = HotkeyGesture(autoSend: true, tapMax: 0.45)
    #expect(gesture.fnDown(at: at(0), controlHeld: false) == [.start])
    #expect(gesture.fnUpMissed(physicalUpAt: at(0.8)) == [.finish(false)])
    #expect(!gesture.active)
}

@Test func abortCaptureClearsActivePressAndIgnoresTheRelease() {
    var gesture = HotkeyGesture(autoSend: true)
    #expect(gesture.fnDown(at: at(0), controlHeld: false) == [.start])
    gesture.abortCapture()
    #expect(!gesture.active)
    #expect(!gesture.fnIsDown)
    #expect(gesture.fnUp(at: at(0.1)) == [])
}

@Test func abortCaptureCancelsDeferredFinish() {
    var gesture = HotkeyGesture(autoSend: false, doubleTapWindow: 0.5)
    _ = gesture.fnDown(at: at(0), controlHeld: false)
    _ = gesture.fnUp(at: at(0.1))
    _ = gesture.fnDown(at: at(1), controlHeld: false)
    #expect(gesture.fnUp(at: at(1.1)) == [])
    #expect(gesture.pendingFinishDue == at(1.6))

    gesture.abortCapture()
    #expect(!gesture.active)
    #expect(!gesture.fnIsDown)
    #expect(gesture.pendingFinishDue == nil)
    #expect(gesture.pendingFinishExpired(at: at(1.6)) == [])
}

@Test func abortCapturePreservesPriorTapRhythm() {
    // The two quick releases remain facts about the user's tap rhythm even if capture
    // ownership is aborted/reset. They can therefore still complete the triple-tap
    // rhythm; abort must not behave like a whole-history reset.
    var gesture = HotkeyGesture(autoSend: true)
    #expect(gesture.fnDown(at: at(0), controlHeld: false) == [.start])
    #expect(gesture.fnUp(at: at(0.08)) == [])
    #expect(gesture.fnDown(at: at(0.22), controlHeld: false) == [])
    #expect(gesture.fnUp(at: at(0.3)) == [.finish(true)])

    gesture.abortCapture()
    #expect(gesture.fnDown(at: at(0.48), controlHeld: false) == [.tripleTap])
}

@Test func missedReleaseFallbackWithoutPhysicalTimeRemainsAConservativeTap() {
    var gesture = HotkeyGesture(autoSend: true, tapMax: 0.45)
    #expect(gesture.fnDown(at: at(0), controlHeld: false) == [.start])
    #expect(gesture.fnUpMissed() == [])
    #expect(gesture.active)
}
