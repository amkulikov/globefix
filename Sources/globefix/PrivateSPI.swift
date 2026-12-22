import Carbon
import CoreFoundation
import Darwin

/// Dynamically loaded private macOS SPIs.
/// Zero static `@_silgen_name` imports: if Apple removes or renames any symbol in a
/// future macOS release, `globefix` degrades gracefully instead of crashing at dyld launch.
final class PrivateSPI: @unchecked Sendable {
    typealias TISGetFnUsageTypeFn = @convention(c) () -> Int32
    typealias TISUpdateFnUsageTypeFn = @convention(c) (Int32) -> Void
    typealias InvalidateSelectedStateFn = @convention(c) () -> Void
    typealias CreateFlattenedInputSourceFn = @convention(c) (
        TISInputSource,
        UnsafeMutablePointer<Unmanaged<CFDictionary>?>
    ) -> UInt8
    typealias CFMessagePortCreatePerProcessRemoteFn = @convention(c) (
        CFAllocator?,
        CFString,
        pid_t
    ) -> Unmanaged<CFMessagePort>?
    typealias GetProcessPIDFn = @convention(c) (
        UnsafePointer<ProcessSerialNumber>,
        UnsafeMutablePointer<pid_t>
    ) -> OSStatus
    /// On arm64e, `SLPSGetKeyFocusProcess` takes two out-pointers:
    /// `ProcessSerialNumber*` (x0) and `UInt8*` (x1).
    typealias SLPSGetKeyFocusProcessFn = @convention(c) (
        UnsafeMutablePointer<ProcessSerialNumber>,
        UnsafeMutablePointer<UInt8>
    ) -> OSStatus

    static let shared = PrivateSPI()

    let tisGetFnUsageType: TISGetFnUsageTypeFn?
    let tisUpdateFnUsageType: TISUpdateFnUsageTypeFn?
    let invalidateAllSelectedInputSourceState: InvalidateSelectedStateFn?
    let createFlattenedInputSource: CreateFlattenedInputSourceFn?
    let messagePortCreatePerProcessRemote: CFMessagePortCreatePerProcessRemoteFn?
    let getProcessPID: GetProcessPIDFn?
    let slpsGetKeyFocusProcess: SLPSGetKeyFocusProcessFn?

    private let skyLightHandle: UnsafeMutableRawPointer?

    private init() {
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT

        self.tisGetFnUsageType = Self.loadSymbol("TISGetFnUsageType", from: defaultHandle)
        self.tisUpdateFnUsageType = Self.loadSymbol("TISUpdateFnUsageType", from: defaultHandle)
        self.invalidateAllSelectedInputSourceState = Self.loadSymbol(
            "_InvalidateAllSelectedInputSourceState",
            from: defaultHandle
        )
        self.createFlattenedInputSource = Self.loadSymbol(
            "_CreateFlattenedInputSource",
            from: defaultHandle
        )
        self.messagePortCreatePerProcessRemote = Self.loadSymbol(
            "CFMessagePortCreatePerProcessRemote",
            from: defaultHandle
        )
        self.getProcessPID = Self.loadSymbol("GetProcessPID", from: defaultHandle)

        let handle = dlopen(
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
            RTLD_LAZY
        )
        self.skyLightHandle = handle
        self.slpsGetKeyFocusProcess = handle.flatMap {
            Self.loadSymbol("SLPSGetKeyFocusProcess", from: $0)
        }
    }

    private static func loadSymbol<T>(
        _ name: String,
        from handle: UnsafeMutableRawPointer?
    ) -> T? {
        guard let sym = dlsym(handle, name) else {
            return nil
        }
        return unsafeBitCast(sym, to: T.self)
    }

    var canUseMachSwitch: Bool {
        createFlattenedInputSource != nil && messagePortCreatePerProcessRemote != nil
    }

    var canControlFnUsage: Bool {
        tisGetFnUsageType != nil && tisUpdateFnUsageType != nil
    }

    func getFnUsageType() -> Int32? {
        if let fn = tisGetFnUsageType {
            return fn()
        }
        var exists: DarwinBoolean = false
        let val = CFPreferencesGetAppIntegerValue(
            "AppleFnUsageType" as CFString,
            "com.apple.HIToolbox" as CFString,
            &exists
        )
        return exists.boolValue ? Int32(exactly: val) : nil
    }

    @discardableResult
    func setFnUsageType(_ usageType: Int32) -> Bool {
        if let fn = tisUpdateFnUsageType {
            fn(usageType)
            return true
        }
        // Fallback: write preference directly (takes effect after logout/re-read).
        CFPreferencesSetAppValue(
            "AppleFnUsageType" as CFString,
            NSNumber(value: usageType),
            "com.apple.HIToolbox" as CFString
        )
        return CFPreferencesAppSynchronize("com.apple.HIToolbox" as CFString)
    }

    struct DiagnosticEntry {
        let name: String
        let available: Bool
        let role: String
    }

    func diagnostics() -> [DiagnosticEntry] {
        [
            DiagnosticEntry(
                name: "TISGetFnUsageType",
                available: tisGetFnUsageType != nil,
                role: "read native Globe action"
            ),
            DiagnosticEntry(
                name: "TISUpdateFnUsageType",
                available: tisUpdateFnUsageType != nil,
                role: "live-update Globe action without reboot"
            ),
            DiagnosticEntry(
                name: "_InvalidateAllSelectedInputSourceState",
                available: invalidateAllSelectedInputSourceState != nil,
                role: "flush stale HIToolbox input source cache"
            ),
            DiagnosticEntry(
                name: "_CreateFlattenedInputSource",
                available: createFlattenedInputSource != nil,
                role: "serialize input source for Mach RPC"
            ),
            DiagnosticEntry(
                name: "CFMessagePortCreatePerProcessRemote",
                available: messagePortCreatePerProcessRemote != nil,
                role: "send Mach RPC to focused app TSM port"
            ),
            DiagnosticEntry(
                name: "SLPSGetKeyFocusProcess",
                available: slpsGetKeyFocusProcess != nil,
                role: "resolve keyboard-focused process (SkyLight)"
            ),
            DiagnosticEntry(
                name: "GetProcessPID",
                available: getProcessPID != nil,
                role: "convert PSN to PID"
            ),
        ]
    }
}
