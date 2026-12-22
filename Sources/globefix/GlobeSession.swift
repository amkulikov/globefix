import Foundation

/// Owns the Fn preference while an event monitor is active.
@MainActor
final class GlobeSession {
    private let files: AgentFiles
    private let fn: any FnPreference
    let foreground: Bool
    private let lock: InstanceLock
    private var original: Int32?

    init(manager: LaunchAgentManager, foreground: Bool) throws {
        files = manager.files
        fn = manager.fn
        self.foreground = foreground
        if foreground {
            // Hold the same lock as install/off, including during foreground shutdown.
            lock = try files.commandLock()
            guard try manager.agentStatus() == .absent,
                  try !files.exists(files.plist), try !files.exists(files.snapshot) else {
                throw GlobeError("Run globefix off before starting a foreground session.")
            }
        } else {
            guard try manager.agentStatus() == .running(getpid()), try files.exists(files.plist) else {
                throw GlobeError("Use globefix run for testing or globefix on for the LaunchAgent.")
            }
            lock = try InstanceLock(files.snapshot)
            guard let saved = try files.originalAction() else {
                throw GlobeError("Missing saved Globe action.")
            }
            original = saved
        }
    }

    /// Called only after the monitor has registered and the event loop is running.
    func activate() throws {
        let current = try fn.currentAction()
        guard current == 0 || fn.canControlFnUsage else {
            throw GlobeError("Live Globe control is unavailable.")
        }
        if foreground {
            try files.saveAction(current)
            original = current
        }
        try fn.apply(0)
        if !foreground {
            try String(getpid()).write(to: files.ready, atomically: true, encoding: .utf8)
        }
    }

    func finish() throws {
        guard let original else { return }
        try fn.apply(original)
        if foreground {
            try files.remove(files.snapshot)
        } else {
            try files.remove(files.ready)
        }
        self.original = nil
    }
}
