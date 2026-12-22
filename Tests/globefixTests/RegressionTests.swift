import Foundation
import Testing
@testable import globefix

@Suite("Tap timing")
struct TimingTests {
    private func tap(
        deliveredDown: Double = 0, deliveredUp: Double = 0.100,
        key: Double? = nil, click: Double? = nil, conflict: Bool = false,
        duration: Double = 0.100
    ) -> TapDecision {
        var detector = GlobeTapDetector()
        _ = detector.handleFlagsChanged(
            keyCode: 63, isGlobeDown: true, hasConflictingModifiers: false,
            eventTimestamp: 100, nowUptime: 100 + deliveredDown, activityAges: { .idle }
        )
        return detector.handleFlagsChanged(
            keyCode: 63, isGlobeDown: false, hasConflictingModifiers: conflict,
            eventTimestamp: 100 + duration, nowUptime: 100 + deliveredUp
        ) {
            InputActivityAges(
                sinceLastKeyDown: key.map { deliveredUp - $0 } ?? 60,
                sinceLastLeftMouseDown: click.map { deliveredUp - $0 } ?? 60,
                sinceLastRightMouseDown: 60,
                sinceLastOtherMouseDown: 60,
                sinceLastSystemDefined: nil
            )
        }
    }

    @Test func queuedEventsRespectBothEdges() {
        let cancelled = TapDecision.cancelled(reason: "activity_during_hold")
        #expect(tap(deliveredDown: 0.045, key: 0.040) == cancelled)
        #expect(tap(key: 0.003) == cancelled)
        #expect(tap(deliveredUp: 0.13, key: 0.11) == .switchInputSource)
        #expect(tap(deliveredUp: 0.13, click: 0.11) == .switchInputSource)
        #expect(tap(deliveredUp: 0.13, key: 0.04, click: 0.11) == cancelled)
        #expect(tap(deliveredUp: 0.13, key: 0.11, click: 0.04) == cancelled)
    }

    @Test func missingModifierAndInvalidTimes() {
        #expect(tap(conflict: true) == .cancelled(reason: "modifier_at_release"))
        #expect(tap(duration: -0.1) != .switchInputSource)
        #expect(tap(duration: .nan) != .switchInputSource)
        #expect(tap(deliveredUp: 0.4, duration: 0.4) != .switchInputSource)
    }

    @Test func probes() {
        let unavailable = InputActivityAges(
            sinceLastKeyDown: 0, sinceLastLeftMouseDown: 0,
            sinceLastRightMouseDown: 0, sinceLastOtherMouseDown: 0,
            sinceLastSystemDefined: .nan
        )
        #expect(!unavailable.hasUsableCounters)
        #expect(!unavailable.tracksSystemDefined)
        #expect(InputActivityAges.idle.hasUsableCounters)
    }
}

@Suite("CLI")
struct OptionTests {
    @Test(arguments: ["nan", "inf", "-inf", "-0.2", "0", "0.05", "2.01", "bad"])
    func rejectInvalidThreshold(_ text: String) {
        #expect(throws: GlobeError.self) { try CLIOptions(["install", "--max-hold", text]) }
    }

    @Test func argumentValidation() throws {
        #expect(throws: GlobeError.self) { try CLIOptions(["run", "--max-hold"]) }
        #expect(throws: GlobeError.self) { try CLIOptions(["on", "--max-hold", "0.2", "--max-hold", "0.4"]) }
        #expect(throws: GlobeError.self) { try CLIOptions(["uninstall", "--unknown"]) }
        #expect(try CLIOptions(["doctor", "--test-globe"]).testGlobe)
        #expect(throws: GlobeError.self) { try CLIOptions(["install", "--test-globe"]) }
        #expect(try CLIOptions(["run", "-v", "--max-hold", "2"]).maxHold == 2)
        #expect(try CLIOptions(["on", "--max-hold", "0.0501"]).maxHold == 0.0501)
    }

    @Test func largeCommandOutput() throws {
        let result = try CommandResult.run("/usr/bin/head", ["-c", "131072", "/dev/zero"])
        #expect(result.status == 0)
        #expect(result.output.utf8.count == 131072)
    }
}

@Suite("InputSwitcher with delayed TIS state")
@MainActor
struct InputSwitcherTests {
    @Test func rapidFallback() {
        var selected: [String] = []
        let switcher = InputSwitcher(fetch: {
            ["A", "B"].map { id in
                InputSwitcher.Source(id: id, name: id, selectViaMach: { false }, selectViaTIS: {
                    selected.append(id)
                    return 0
                })
            }
        }, currentID: { "A" })
        switcher.switchToNext()
        switcher.switchToNext()
        #expect(selected == ["B", "A"])
    }

    @Test func failedSelectionRefreshesStaleListOnce() {
        var enabled = ["A", "B"]
        var selected: [String] = []
        let switcher = InputSwitcher(fetch: {
            enabled.map { id in
                InputSwitcher.Source(id: id, name: id, selectViaMach: { false }, selectViaTIS: {
                    selected.append(id)
                    return enabled.contains(id) ? 0 : -50
                })
            }
        }, currentID: { "A" })
        enabled = ["A", "C"]
        switcher.switchToNext()
        #expect(selected == ["B", "C"])
    }

    @Test func failedSelectionDoesNotAdvance() {
        var selected: [String] = []
        let switcher = InputSwitcher(fetch: {
            ["A", "B", "C"].map { id in
                InputSwitcher.Source(id: id, name: id, selectViaMach: { false }, selectViaTIS: {
                    selected.append(id)
                    return -50
                })
            }
        }, currentID: { "A" })
        switcher.switchToNext()
        switcher.switchToNext()
        #expect(selected == ["B", "B"])
    }
}
