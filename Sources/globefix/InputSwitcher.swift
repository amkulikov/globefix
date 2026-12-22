import AppKit
import Carbon
import CoreFoundation
import OSLog

/// Switches macOS keyboard input sources instantly via the focused app's TSM Mach port
/// (bypassing `TextInputSwitcher.app` HUD and avoiding the `TISSelectInputSource`
/// inline-indicator race), with automatic fallback to public `TISSelectInputSource`.
@MainActor
final class InputSwitcher {
    private static let logger = Logger(subsystem: "local.globefix", category: "switcher")
    private static let tsmPortName = "com.apple.tsm.portname" as CFString
    private static let tsmSetInputSourceSelectedMsgID: Int32 = 7
    /// Dedicated private RunLoop mode prevents re-entrant `flagsChanged` delivery
    /// while waiting for a Mach reply.
    private static let replyRunLoopMode = "local.globefix.tsm.reply" as CFString
    private static let machTimeoutSeconds: CFTimeInterval = 0.025

    struct Source {
        let id: String
        let name: String
        let selectViaMach: () -> Bool
        let selectViaTIS: () -> OSStatus
    }

    private let fetch: () -> [Source]
    private let currentID: () -> String
    private let verbose: Bool
    private var cycler = InputSourceCycler()
    private var sources: [Source] = []

    convenience init(spi: PrivateSPI = .shared, verbose: Bool = false) {
        self.init(verbose: verbose, fetch: {
            Self.fetchSelectableInputSources().map { source in
                let id = Self.sourceProperty(source, kTISPropertyInputSourceID)
                return Source(
                    id: id,
                    name: Self.sourceProperty(source, kTISPropertyLocalizedName),
                    selectViaMach: { Self.switchViaFocusedAppMachPort(source, targetID: id, spi: spi) },
                    selectViaTIS: { TISSelectInputSource(source) }
                )
            }
        }, currentID: {
            spi.invalidateAllSelectedInputSourceState?()
            return Self.currentInputSourceID()
        })
    }

    init(verbose: Bool = false, fetch: @escaping () -> [Source], currentID: @escaping () -> String) {
        self.verbose = verbose
        self.fetch = fetch
        self.currentID = currentID
        sources = fetch()
    }

    func handleInputSourceChangedExternally() {
        cycler.clearPending()
    }

    func handleEnabledSourcesChanged() {
        cycler.clearPending()
        sources = fetch()
    }

    func resetTransientState() {
        handleEnabledSourcesChanged()
    }

    var selectableSourceCount: Int { sources.count }
    var selectableSourceDescriptions: [(id: String, name: String)] {
        sources.map { ($0.id, $0.name) }
    }

    static func currentInputSourceID() -> String {
        guard let ref = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            return ""
        }
        return sourceProperty(ref, kTISPropertyInputSourceID)
    }

    func switchToNext() {
        if sources.count < 2 { handleEnabledSourcesChanged() }
        for attempt in 0...1 {
            let current = currentID()
            guard !current.isEmpty, let nextIndex = cycler.nextSourceIndex(
                sourceIDs: sources.map(\.id),
                actualCurrentID: current,
                nowUptime: ProcessInfo.processInfo.systemUptime
            ) else {
                log("skipped: current input source unavailable or fewer than two sources")
                return
            }

            let next = sources[nextIndex]
            if next.selectViaMach() {
                log("switched via Mach RPC: \(current) -> \(next.id)")
                return
            }
            let status = next.selectViaTIS()
            if status == noErr {
                // Keep the pending ID until TIS catches up or we receive a notification.
                log("selected via TIS: \(current) -> \(next.id)")
                return
            }

            log("TIS selection failed for \(next.id) (status=\(status))")
            let oldIDs = sources.map(\.id)
            handleEnabledSourcesChanged()
            // Retry once only if the list changed and the first target disappeared.
            guard attempt == 0, sources.map(\.id) != oldIDs,
                  !sources.contains(where: { $0.id == next.id }) else { return }
        }
    }

    private static func switchViaFocusedAppMachPort(
        _ source: TISInputSource, targetID: String, spi: PrivateSPI
    ) -> Bool {
        guard let createFlattened = spi.createFlattenedInputSource,
              let createRemotePort = spi.messagePortCreatePerProcessRemote,
              let pid = focusedProcessPID(spi: spi),
              pid > 0,
              pid != getpid() else {
            return false
        }

        var flatUnmanaged: Unmanaged<CFDictionary>?
        guard createFlattened(source, &flatUnmanaged) != 0,
              let flatDict = flatUnmanaged?.takeRetainedValue() else {
            return false
        }

        let payload: CFDictionary = [
            "tsmInputSourceSelectedInpSrcKey" as CFString: flatDict,
        ] as CFDictionary

        guard let requestData = CFPropertyListCreateData(
            kCFAllocatorDefault,
            payload,
            .binaryFormat_v1_0,
            0,
            nil
        )?.takeRetainedValue() else {
            return false
        }

        guard let port = createRemotePort(
            kCFAllocatorDefault,
            Self.tsmPortName,
            pid
        )?.takeRetainedValue() else {
            return false
        }
        defer { CFMessagePortInvalidate(port) }

        var returnDataUnmanaged: Unmanaged<CFData>?
        let status = CFMessagePortSendRequest(
            port,
            Self.tsmSetInputSourceSelectedMsgID,
            requestData,
            Self.machTimeoutSeconds,
            Self.machTimeoutSeconds,
            Self.replyRunLoopMode,
            &returnDataUnmanaged
        )

        guard status == kCFMessagePortSuccess else {
            return false
        }

        if let replyData = returnDataUnmanaged?.takeRetainedValue(),
           let replyDict = CFPropertyListCreateWithData(
               kCFAllocatorDefault,
               replyData,
               0,
               nil,
               nil
           )?.takeRetainedValue() as? [String: Any],
           let errCode = replyDict["tsmMessageResultErrorKey"] as? Int,
           errCode != 0 {
            return false
        }

        spi.invalidateAllSelectedInputSourceState?()
        if Self.currentInputSourceID() == targetID {
            return true
        }
        return false
    }

    private static func focusedProcessPID(spi: PrivateSPI) -> pid_t? {
        if let getKeyFocus = spi.slpsGetKeyFocusProcess,
           let getPID = spi.getProcessPID {
            var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 0)
            var outFlag: UInt8 = 0
            if getKeyFocus(&psn, &outFlag) == noErr {
                var pid: pid_t = 0
                if getPID(&psn, &pid) == noErr, pid > 0 {
                    return pid
                }
            }
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    static func fetchSelectableInputSources() -> [TISInputSource] {
        let filter: CFDictionary = [
            kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
            kTISPropertyInputSourceIsSelectCapable as String: true,
            kTISPropertyInputSourceIsEnabled as String: true,
        ] as CFDictionary

        guard let listRef = TISCreateInputSourceList(filter, false)?.takeRetainedValue(),
              let allSources = listRef as? [TISInputSource] else {
            return []
        }

        return allSources.filter { source in
            let type = sourceProperty(source, kTISPropertyInputSourceType)
            return type == (kTISTypeKeyboardLayout as String)
                || type == (kTISTypeKeyboardInputMethodWithoutModes as String)
                || type == (kTISTypeKeyboardInputMode as String)
        }
    }

    static func sourceProperty(_ source: TISInputSource, _ key: CFString) -> String {
        guard let ptr = TISGetInputSourceProperty(source, key) else { return "" }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }

    private func log(_ message: String) {
        Self.logger.debug("\(message, privacy: .public)")
        if verbose {
            fputs("[globefix] \(message)\n", stderr)
        }
    }
}
