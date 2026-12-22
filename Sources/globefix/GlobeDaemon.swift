import AppKit
import Carbon
import CoreGraphics
import OSLog

/// Headless background engine that intercepts clean Globe/Fn taps via `.flagsChanged`
/// without requiring Accessibility or Input Monitoring permissions.
@MainActor
final class GlobeDaemon {
    private static let logger = Logger(subsystem: "local.globefix", category: "daemon")
    private static let defaultsMaxHoldKey = "maxHoldSeconds"
    /// `NX_SYSDEFINED` (brightness, volume, media keys).
    static let systemDefinedEventType = CGEventType(rawValue: 14)

    private let spi: PrivateSPI
    private let switcher: InputSwitcher
    private var detector: GlobeTapDetector
    private let verbose: Bool
    private let session: GlobeSession
    private var trackSystemDefined = false
    private var active = false

    private var activityToken: NSObjectProtocol?
    private var flagsMonitor: Any?
    private var signalSources: [DispatchSourceSignal] = []

    init(
        session: GlobeSession,
        spi: PrivateSPI = .shared,
        maxHoldDuration: TimeInterval? = nil,
        verbose: Bool = false
    ) {
        self.spi = spi
        self.switcher = InputSwitcher(spi: spi, verbose: verbose)
        let configuredHold = maxHoldDuration
            ?? Self.readConfiguredMaxHold()
            ?? 0.40
        self.detector = GlobeTapDetector(maxHoldDuration: configuredHold)
        self.verbose = verbose
        self.session = session
    }

    private static func readConfiguredMaxHold() -> TimeInterval? {
        let val = UserDefaults.standard.double(forKey: defaultsMaxHoldKey)
        return CLIOptions.validHold(val) ? val : nil
    }

    /// A single zero can be a recent input event. Persistent zeros usually mean
    /// that the process cannot access the WindowServer in this session.
    static func probeActivity() -> InputActivityAges {
        var sample = queryActivityAges(includeSystemDefined: true)
        for _ in 0..<4 {
            if sample.hasUsableCounters && sample.tracksSystemDefined { break }
            usleep(25_000)
            sample = queryActivityAges(includeSystemDefined: true)
        }
        return sample
    }

    func run() -> Never {
        guard switcher.selectableSourceCount >= 2 else {
            fail("Fewer than two keyboard input sources enabled.")
        }
        let sample = Self.probeActivity()
        guard sample.hasUsableCounters else {
            fail("WindowServer event counters are unavailable. Run globefix doctor.")
        }
        trackSystemDefined = sample.tracksSystemDefined

        // Prevent App Nap throttling while still allowing idle system sleep.
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Instant Globe key input source switching"
        )

        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        installObservers()
        installSignalHandlers()

        flagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleFlagsChanged(event)
            }
        }

        guard flagsMonitor != nil else {
            fail("Failed to register the global flagsChanged monitor.")
        }
        DispatchQueue.main.async { [self] in
            do {
                try session.activate()
                active = true
                if session.foreground {
                    fputs("Running globefix. Ctrl+C restores your previous Globe action.\n", stderr)
                }
                log("started (maxHold=\(detector.maxHoldDuration)s, machRPC=\(spi.canUseMachSwitch), "
                    + "sysDefined=\(trackSystemDefined), sources=\(switcher.selectableSourceCount))")
            } catch {
                fail(String(describing: error))
            }
        }
        app.run()
        shutdown(status: 0)
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        guard active else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isGlobeDown = flags.contains(.function)
        // Exclude `.capsLock` so Globe keeps working when Caps Lock is ON.
        let conflictingModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        let hasConflicting = !flags.intersection(conflictingModifiers).isEmpty

        let decision = detector.handleFlagsChanged(
            keyCode: event.keyCode,
            isGlobeDown: isGlobeDown,
            hasConflictingModifiers: hasConflicting,
            eventTimestamp: event.timestamp,
            nowUptime: ProcessInfo.processInfo.systemUptime
        ) { [trackSystemDefined] in
            Self.queryActivityAges(includeSystemDefined: trackSystemDefined)
        }

        switch decision {
        case .ignore:
            break
        case .switchInputSource:
            autoreleasepool {
                switcher.switchToNext()
            }
        case .cancelled(let reason):
            log("tap cancelled: \(reason)")
        }
    }

    static func queryActivityAges(includeSystemDefined: Bool) -> InputActivityAges {
        let keyDown = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        let leftClick = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
        let rightClick = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .rightMouseDown)
        let otherClick = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .otherMouseDown)
        let sysDefined: TimeInterval? = if includeSystemDefined, let sysType = systemDefinedEventType {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: sysType)
        } else {
            nil
        }
        return InputActivityAges(
            sinceLastKeyDown: keyDown,
            sinceLastLeftMouseDown: leftClick,
            sinceLastRightMouseDown: rightClick,
            sinceLastOtherMouseDown: otherClick,
            sinceLastSystemDefined: sysDefined
        )
    }

    private func installObservers() {
        let distCenter = DistributedNotificationCenter.default()
        distCenter.addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.switcher.handleInputSourceChangedExternally()
            }
        }

        distCenter.addObserver(
            forName: NSNotification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.switcher.handleEnabledSourcesChanged()
                self?.log("refreshed enabled input sources cache")
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        let resetEvents: [NSNotification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ]
        for name in resetEvents {
            wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.detector.reset()
                    self?.switcher.resetTransientState()
                    self?.log("state reset on \(name.rawValue)")
                }
            }
        }
    }

    private func installSignalHandlers() {
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.shutdown(status: 0)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func fail(_ message: String) -> Never {
        Self.logger.error("\(message, privacy: .public)")
        fputs("ERROR: \(message)\n", stderr)
        shutdown(status: 2)
    }

    private func shutdown(status: Int32) -> Never {
        if let monitor = flagsMonitor {
            NSEvent.removeMonitor(monitor)
            flagsMonitor = nil
        }
        do {
            try session.finish()
        } catch {
            Self.logger.error("Failed to restore Globe: \(String(describing: error), privacy: .public)")
            fputs("ERROR: \(error) Retry globefix off.\n", stderr)
            exit(1)
        }
        exit(status)
    }

    private func log(_ message: String) {
        Self.logger.info("\(message, privacy: .public)")
        if verbose {
            fputs("[globefix] \(message)\n", stderr)
        }
    }
}
