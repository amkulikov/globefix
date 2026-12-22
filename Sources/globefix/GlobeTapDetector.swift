import Foundation

/// Ages (seconds since last event) queried from WindowServer on Globe key release.
struct InputActivityAges: Equatable, Sendable {
    let sinceLastKeyDown: TimeInterval
    let sinceLastLeftMouseDown: TimeInterval
    let sinceLastRightMouseDown: TimeInterval
    let sinceLastOtherMouseDown: TimeInterval
    /// Optional age of last `NX_SYSDEFINED` event (brightness/volume/media keys).
    /// Nil if the OS does not track this event type reliably.
    let sinceLastSystemDefined: TimeInterval?

    static let idle = InputActivityAges(
        sinceLastKeyDown: 60,
        sinceLastLeftMouseDown: 60,
        sinceLastRightMouseDown: 60,
        sinceLastOtherMouseDown: 60,
        sinceLastSystemDefined: 60
    )

    private var requiredAges: [TimeInterval] {
        [sinceLastKeyDown, sinceLastLeftMouseDown, sinceLastRightMouseDown, sinceLastOtherMouseDown]
    }

    var hasUsableCounters: Bool { requiredAges.allSatisfy { $0.isFinite && $0 > 0 } }

    var tracksSystemDefined: Bool {
        guard let age = sinceLastSystemDefined else { return false }
        return age.isFinite && age > 0
    }

    func containsActivity(in interval: ClosedRange<TimeInterval>, sampledAt now: TimeInterval) -> Bool {
        // An event after release must not mask an in-flight event of a different type.
        (requiredAges + [sinceLastSystemDefined].compactMap { $0 }).contains { age in
            age.isFinite && age >= 0 && interval.contains(now - age)
        }
    }
}

enum TapDecision: Equatable, Sendable {
    case ignore
    case switchInputSource
    case cancelled(reason: String)
}

/// Pure, deterministic state machine that distinguishes a solitary Globe/Fn tap
/// from held modifier combos (Globe+Delete, Fn+arrows, Fn+F-keys, Globe+click, etc.).
struct GlobeTapDetector: Sendable {
    static let globeKeyCode: UInt16 = 63 // kVK_Function

    var maxHoldDuration: TimeInterval
    var clockSkewTolerance: TimeInterval

    private(set) var isCandidate: Bool = false
    private var downEventTimestamp: TimeInterval = 0

    init(
        maxHoldDuration: TimeInterval = 0.40,
        clockSkewTolerance: TimeInterval = 0.001
    ) {
        self.maxHoldDuration = maxHoldDuration
        self.clockSkewTolerance = clockSkewTolerance
    }

    mutating func reset() {
        isCandidate = false
        downEventTimestamp = 0
    }

    mutating func handleFlagsChanged(
        keyCode: UInt16,
        isGlobeDown: Bool,
        hasConflictingModifiers: Bool,
        eventTimestamp: TimeInterval,
        nowUptime: TimeInterval,
        activityAges: () -> InputActivityAges
    ) -> TapDecision {
        // Any other modifier key (including Caps Lock press itself) cancels an in-flight Globe hold.
        guard keyCode == Self.globeKeyCode else {
            let wasCandidate = isCandidate
            isCandidate = false
            return wasCandidate ? .cancelled(reason: "other_modifier_key(\(keyCode))") : .ignore
        }

        if isGlobeDown && !hasConflictingModifiers {
            downEventTimestamp = eventTimestamp
            isCandidate = true
            return .ignore
        }

        if !isGlobeDown && isCandidate {
            isCandidate = false

            guard !hasConflictingModifiers else { return .cancelled(reason: "modifier_at_release") }
            let heldDuration = eventTimestamp - downEventTimestamp
            guard heldDuration.isFinite, heldDuration >= 0, nowUptime.isFinite,
                  eventTimestamp <= nowUptime + clockSkewTolerance else {
                return .cancelled(reason: "invalid_timestamp")
            }
            if eventTimestamp >= downEventTimestamp + maxHoldDuration {
                return .cancelled(reason: String(format: "held_too_long(%.3fs)", heldDuration))
            }

            // NSEvent timestamps and systemUptime measure seconds since boot.
            // The callbacks may arrive much later than either physical key transition.
            let interval = (downEventTimestamp - clockSkewTolerance)...(eventTimestamp + clockSkewTolerance)
            if activityAges().containsActivity(in: interval, sampledAt: nowUptime) {
                return .cancelled(reason: "activity_during_hold")
            }

            return .switchInputSource
        }

        isCandidate = false
        return .ignore
    }
}

/// Pure helper to choose the next input source ID cleanly, accounting for rapid
/// sequential taps where HIToolbox's current source hasn't visibly settled yet.
struct InputSourceCycler: Sendable {
    var pendingWindow: TimeInterval = 0.25
    private(set) var pendingSourceID: String?
    private var pendingTimestamp: TimeInterval = 0

    mutating func clearPending() {
        pendingSourceID = nil
        pendingTimestamp = 0
    }

    mutating func nextSourceIndex(
        sourceIDs: [String],
        actualCurrentID: String,
        nowUptime: TimeInterval
    ) -> Int? {
        guard sourceIDs.count > 1 else { return nil }

        let effectiveCurrentID: String
        if let pending = pendingSourceID,
           nowUptime >= pendingTimestamp,
           nowUptime - pendingTimestamp < pendingWindow {
            effectiveCurrentID = pending
        } else {
            effectiveCurrentID = actualCurrentID
        }

        let nextIndex: Int
        if let currentIndex = sourceIDs.firstIndex(of: effectiveCurrentID) {
            nextIndex = (currentIndex + 1) % sourceIDs.count
        } else {
            nextIndex = 0
        }

        pendingSourceID = sourceIDs[nextIndex]
        pendingTimestamp = nowUptime
        return nextIndex
    }
}
