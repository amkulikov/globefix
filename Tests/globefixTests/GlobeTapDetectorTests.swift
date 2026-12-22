import Testing
@testable import globefix

@Suite("GlobeTapDetector")
struct GlobeTapDetectorTests {
    @Test("Clean short Globe tap triggers input source switch")
    func cleanShortTap() {
        var detector = GlobeTapDetector(maxHoldDuration: 0.40)

        let down = detector.handleFlagsChanged(
            keyCode: GlobeTapDetector.globeKeyCode,
            isGlobeDown: true,
            hasConflictingModifiers: false,
            eventTimestamp: 100.0,
            nowUptime: 100.0,
            activityAges: { .idle }
        )
        #expect(down == .ignore)
        #expect(detector.isCandidate)

        let up = detector.handleFlagsChanged(
            keyCode: GlobeTapDetector.globeKeyCode,
            isGlobeDown: false,
            hasConflictingModifiers: false,
            eventTimestamp: 100.08,
            nowUptime: 100.08,
            activityAges: { .idle }
        )
        #expect(up == .switchInputSource)
        #expect(!detector.isCandidate)
    }

    @Test("Holding Globe longer than maxHoldDuration cancels switch")
    func holdTooLongCancels() {
        var detector = GlobeTapDetector(maxHoldDuration: 0.40)

        _ = detector.handleFlagsChanged(
            keyCode: 63,
            isGlobeDown: true,
            hasConflictingModifiers: false,
            eventTimestamp: 10.0,
            nowUptime: 10.0,
            activityAges: { .idle }
        )

        let up = detector.handleFlagsChanged(
            keyCode: 63,
            isGlobeDown: false,
            hasConflictingModifiers: false,
            eventTimestamp: 10.45,
            nowUptime: 10.45,
            activityAges: { .idle }
        )
        if case .cancelled(let reason) = up {
            #expect(reason.contains("held_too_long"))
        } else {
            Issue.record("Expected cancelled, got \(up)")
        }
    }

    @Test("Key pressed while holding Globe (e.g. Globe+Delete) cancels switch")
    func keyPressedDuringHoldCancels() {
        var detector = GlobeTapDetector(maxHoldDuration: 0.40)

        _ = detector.handleFlagsChanged(
            keyCode: 63,
            isGlobeDown: true,
            hasConflictingModifiers: false,
            eventTimestamp: 50.0,
            nowUptime: 50.0,
            activityAges: { .idle }
        )

        // Elapsed = 0.15s, keyDown happened 0.05s ago (during the hold)
        let ages = InputActivityAges(
            sinceLastKeyDown: 0.05,
            sinceLastLeftMouseDown: 10,
            sinceLastRightMouseDown: 10,
            sinceLastOtherMouseDown: 10,
            sinceLastSystemDefined: 10
        )
        let up = detector.handleFlagsChanged(
            keyCode: 63,
            isGlobeDown: false,
            hasConflictingModifiers: false,
            eventTimestamp: 50.15,
            nowUptime: 50.15,
            activityAges: { ages }
        )
        if case .cancelled(let reason) = up {
            #expect(reason.contains("activity_during_hold"))
        } else {
            Issue.record("Expected cancelled, got \(up)")
        }
    }

    @Test("Media key (NX_SYSDEFINED) during Fn hold cancels switch")
    func mediaKeyDuringHoldCancels() {
        var detector = GlobeTapDetector(maxHoldDuration: 0.40)

        _ = detector.handleFlagsChanged(
            keyCode: 63,
            isGlobeDown: true,
            hasConflictingModifiers: false,
            eventTimestamp: 70.0,
            nowUptime: 70.0,
            activityAges: { .idle }
        )

        let ages = InputActivityAges(
            sinceLastKeyDown: 10,
            sinceLastLeftMouseDown: 10,
            sinceLastRightMouseDown: 10,
            sinceLastOtherMouseDown: 10,
            sinceLastSystemDefined: 0.04
        )
        let up = detector.handleFlagsChanged(
            keyCode: 63,
            isGlobeDown: false,
            hasConflictingModifiers: false,
            eventTimestamp: 70.12,
            nowUptime: 70.12,
            activityAges: { ages }
        )
        if case .cancelled(let reason) = up {
            #expect(reason.contains("activity_during_hold"))
        } else {
            Issue.record("Expected cancelled, got \(up)")
        }
    }

    @Test("Other modifier pressed during Globe hold (e.g. Globe+Ctrl tiling) cancels switch")
    func otherModifierDuringHoldCancels() {
        var detector = GlobeTapDetector(maxHoldDuration: 0.40)

        _ = detector.handleFlagsChanged(
            keyCode: 63,
            isGlobeDown: true,
            hasConflictingModifiers: false,
            eventTimestamp: 20.0,
            nowUptime: 20.0,
            activityAges: { .idle }
        )

        let ctrlDown = detector.handleFlagsChanged(
            keyCode: 59, // Control
            isGlobeDown: true,
            hasConflictingModifiers: true,
            eventTimestamp: 20.05,
            nowUptime: 20.05,
            activityAges: { .idle }
        )
        if case .cancelled(let reason) = ctrlDown {
            #expect(reason.contains("other_modifier_key"))
        } else {
            Issue.record("Expected cancelled on Ctrl press, got \(ctrlDown)")
        }

        let globeUp = detector.handleFlagsChanged(
            keyCode: 63,
            isGlobeDown: false,
            hasConflictingModifiers: false,
            eventTimestamp: 20.12,
            nowUptime: 20.12,
            activityAges: { .idle }
        )
        #expect(globeUp == .ignore)
    }

    @Test("Reset clears pending candidate (sleep/wake safety)")
    func resetClearsCandidate() {
        var detector = GlobeTapDetector(maxHoldDuration: 0.40)

        _ = detector.handleFlagsChanged(
            keyCode: 63,
            isGlobeDown: true,
            hasConflictingModifiers: false,
            eventTimestamp: 30.0,
            nowUptime: 30.0,
            activityAges: { .idle }
        )
        #expect(detector.isCandidate)

        detector.reset()
        #expect(!detector.isCandidate)

        let up = detector.handleFlagsChanged(
            keyCode: 63,
            isGlobeDown: false,
            hasConflictingModifiers: false,
            eventTimestamp: 30.05,
            nowUptime: 30.05,
            activityAges: { .idle }
        )
        #expect(up == .ignore)
    }

    @Test("Typing immediately before Globe tap still switches")
    func keyDownJustBeforeGlobeStillSwitches() {
        var detector = GlobeTapDetector(maxHoldDuration: 0.40)

        _ = detector.handleFlagsChanged(
            keyCode: 63,
            isGlobeDown: true,
            hasConflictingModifiers: false,
            eventTimestamp: 40.0,
            nowUptime: 40.0,
            activityAges: { .idle }
        )

        // Elapsed = 0.08s; last keyDown was 0.10s ago (20ms before Globe went down)
        let ages = InputActivityAges(
            sinceLastKeyDown: 0.10,
            sinceLastLeftMouseDown: 10,
            sinceLastRightMouseDown: 10,
            sinceLastOtherMouseDown: 10,
            sinceLastSystemDefined: nil
        )
        let up = detector.handleFlagsChanged(
            keyCode: 63,
            isGlobeDown: false,
            hasConflictingModifiers: false,
            eventTimestamp: 40.08,
            nowUptime: 40.08,
            activityAges: { ages }
        )
        #expect(up == .switchInputSource)
    }
}

@Suite("InputSourceCycler")
struct InputSourceCyclerTests {
    @Test("Toggles cleanly between two sources and handles rapid double-tap")
    func rapidDoubleTap() {
        var cycler = InputSourceCycler(pendingWindow: 0.25)
        let sources = ["com.apple.keylayout.ABC", "com.apple.keylayout.RussianWin"]

        // First tap: ABC -> RussianWin
        let first = cycler.nextSourceIndex(
            sourceIDs: sources,
            actualCurrentID: "com.apple.keylayout.ABC",
            nowUptime: 10.0
        )
        #expect(first == 1)

        // Second tap 50ms later while OS still reports ABC: should flip back to ABC (index 0)
        let second = cycler.nextSourceIndex(
            sourceIDs: sources,
            actualCurrentID: "com.apple.keylayout.ABC",
            nowUptime: 10.05
        )
        #expect(second == 0)

        // After pending window expires, reads actualCurrentID again
        let third = cycler.nextSourceIndex(
            sourceIDs: sources,
            actualCurrentID: "com.apple.keylayout.RussianWin",
            nowUptime: 11.0
        )
        #expect(third == 0)
    }

    @Test("Returns nil when fewer than 2 sources exist")
    func singleSourceReturnsNil() {
        var cycler = InputSourceCycler()
        let idx = cycler.nextSourceIndex(
            sourceIDs: ["com.apple.keylayout.ABC"],
            actualCurrentID: "com.apple.keylayout.ABC",
            nowUptime: 1.0
        )
        #expect(idx == nil)
    }
}
