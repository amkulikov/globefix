import AppKit
import Carbon
import Foundation

extension LaunchAgentManager {
    func doctor(testGlobe: Bool) throws -> Int32 {
        let spi = PrivateSPI.shared
        print("=== globefix doctor ===")
        print("OS:      \(ProcessInfo.processInfo.operatingSystemVersionString)")
        #if arch(arm64)
        print("Arch:    arm64")
        #else
        print("Arch:    non-arm64 (unsupported for arm64e SkyLight ABI)")
        #endif

        let fnVal = spi.getFnUsageType().map(String.init) ?? "unset/unknown"
        print("FnUsage: \(fnVal) (0=Do Nothing, 1=Change Input Source, 2=Emoji, 3=Dictation)")
        let secure = IsSecureEventInputEnabled()
        print("SecureInput active: \(secure)")

        let switcher = InputSwitcher(spi: spi)
        let current = InputSwitcher.currentInputSourceID()
        print("\nSelectable keyboard input sources (\(switcher.selectableSourceCount)):")
        for item in switcher.selectableSourceDescriptions {
            let marker = item.id == current ? "*" : " "
            print("  \(marker) \(item.name) [\(item.id)]")
        }

        print("\nDynamic private SPI symbols:")
        for entry in spi.diagnostics() {
            let tag = entry.available ? "OK     " : "MISSING"
            print("  [\(tag)] \(entry.name) — \(entry.role)")
        }
        print("  -> Mach fast-path ready: \(spi.canUseMachSwitch)")
        print("  -> Live Fn toggle ready: \(spi.canControlFnUsage)")

        let ages = GlobeDaemon.probeActivity()
        let sysTracked = ages.tracksSystemDefined
        print("\nWindowServer event age probe:")
        print(String(format: "  keyDown:        %.3fs", ages.sinceLastKeyDown))
        print(String(format: "  leftMouseDown:  %.3fs", ages.sinceLastLeftMouseDown))
        print(String(format: "  rightMouseDown: %.3fs", ages.sinceLastRightMouseDown))
        print(String(format: "  otherMouseDown: %.3fs", ages.sinceLastOtherMouseDown))
        if let sys = ages.sinceLastSystemDefined {
            print(String(format: "  sysDefined(14): %.3fs (tracking enabled: %@)", sys, sysTracked ? "yes" : "no"))
        }

        try status()
        if !ages.hasUsableCounters { print("ERROR: WindowServer event counters unavailable.") }
        if !sysTracked { print("WARNING: media key tracking is unavailable.") }
        if !spi.canControlFnUsage { print("WARNING: live Globe updates unavailable.") }
        if secure { print("WARNING: Secure Input can prevent delivery of Globe events.") }
        if !testGlobe { print("Use doctor --test-globe to check physical Globe events.") }
        guard let action = try? spi.currentAction(), action == 0 || spi.canControlFnUsage,
              ages.hasUsableCounters, switcher.selectableSourceCount >= 2 else { return 2 }
        if testGlobe {
            guard !secure else { throw GlobeError("Leave the secure input field and retry.") }
            try testGlobeDelivery()
        }
        return 0
    }

    private func testGlobeDelivery() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        var pressed = false
        let monitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { event in
            guard event.keyCode == GlobeTapDetector.globeKeyCode else { return }
            if event.modifierFlags.contains(.function) {
                pressed = true
            } else if pressed {
                print("OK: received both Globe press and release.")
                exit(0)
            }
        }
        guard monitor != nil else { throw GlobeError("Could not register a Globe monitor.") }
        fputs("Tap Globe within 10 seconds. Its configured action will still run.\n", stderr)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            fputs("ERROR: no complete Globe tap received.\n", stderr)
            exit(2)
        }
        app.run()
        throw GlobeError("Event loop stopped before receiving a complete Globe tap.")
    }
}
