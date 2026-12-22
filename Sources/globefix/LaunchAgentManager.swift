import Foundation

@MainActor
struct LaunchAgentManager {
    var files = AgentFiles(home: FileManager.default.homeDirectoryForCurrentUser)
    var fn: any FnPreference = PrivateSPI.shared
    var command: @MainActor (String, [String]) throws -> CommandResult = CommandResult.run
    var sourceCount: @MainActor () -> Int = { InputSwitcher.fetchSelectableInputSources().count }
    var pollAttempts = 100

    private var domain: String { "gui/\(getuid())" }
    private var service: String { "\(domain)/\(AgentFiles.label)" }

    func agentStatus() throws -> AgentStatus {
        try AgentStatus(command("/bin/launchctl", ["print", service]))
    }

    func status() throws {
        let state: String
        switch try agentStatus() {
        case .absent:
            if try files.exists(files.plist) {
                state = "STOPPED"
            } else if try files.exists(files.snapshot) {
                state = "FOREGROUND OR INTERRUPTED (use off to recover after a crash)"
            } else if try files.exists(files.paused) {
                state = "PAUSED"
            } else {
                state = "NOT INSTALLED"
            }
        case .loaded: state = "LOADED (no running process)"
        case .running(let pid):
            state = files.readyPID() == pid ? "RUNNING" : "RUNNING (readiness unconfirmed)"
        }
        print("Agent (\(AgentFiles.label)): \(state)")
        print("AppleFnUsageType: \(fn.getFnUsageType().map(String.init) ?? "unknown")")
    }

    func install(maxHold: TimeInterval?, executable: URL? = Bundle.main.executableURL) throws {
        guard sourceCount() >= 2 else {
            throw GlobeError("At least two enabled keyboard input sources are required.")
        }
        guard let source = executable?.resolvingSymlinksInPath(),
              FileManager.default.isExecutableFile(atPath: source.path) else {
            throw GlobeError("Cannot locate current executable.")
        }
        let lock = try files.commandLock()
        defer { withExtendedLifetime(lock) {} }

        let hold = try maxHold ?? previousMaxHold()
        let plistData = try makePlist(maxHold: hold)
        let saved = try files.originalAction()
        let original = try saved ?? fn.currentAction()
        guard fn.canControlFnUsage || original == 0 else {
            throw GlobeError("Live Globe control is unavailable. Check globefix doctor.")
        }

        let fm = FileManager.default
        let agents = files.plist.deletingLastPathComponent()
        try fm.createDirectory(at: agents, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let staged = files.directory.appendingPathComponent("globefix.tmp.\(id)")
        let stagedPlist = agents.appendingPathComponent(".globefix.\(id).tmp")
        let backup = files.directory.appendingPathComponent("globefix.previous.\(id)")
        defer {
            try? files.remove(staged)
            try? files.remove(stagedPlist)
        }

        // Prepare everything before touching a working agent. Keep the old signed inode.
        try fm.copyItem(at: source, to: staged)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staged.path)
        try command("/usr/bin/codesign", ["-s", "-", "-f", staged.path]).check("codesign")
        try command("/usr/bin/codesign", ["--verify", staged.path]).check("codesign --verify")
        try plistData.write(to: stagedPlist, options: .withoutOverwriting)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: stagedPlist.path)
        let hadBinary = try files.exists(files.binary)
        let wasPaused = try files.exists(files.paused)
        if hadBinary && !wasPaused && saved == nil {
            throw GlobeError("Refusing to replace an unrecognized file at \(files.binary.path).")
        }
        if hadBinary { try fm.linkItem(at: files.binary, to: backup) }
        var keepBackup = false
        defer { if !keepBackup { try? files.remove(backup) } }

        try pause()
        var replaced = false
        do {
            try files.remove(files.ready)
            try files.saveAction(original)
            try files.replace(files.binary, with: staged)
            replaced = true
            try files.replace(files.plist, with: stagedPlist)
            try command("/bin/launchctl", ["bootstrap", domain, files.plist.path]).check("launchctl bootstrap")
            try waitForReady()
            try files.remove(files.paused)
        } catch let failure {
            do {
                try pause(keepConfiguration: false)
                if replaced {
                    if hadBinary {
                        try files.replace(files.binary, with: backup)
                    } else {
                        try files.remove(files.binary)
                    }
                }
            } catch {
                keepBackup = hadBinary && replaced
                let recovery = keepBackup ? " Previous binary: \(backup.path)." : ""
                throw GlobeError("\(failure) Rollback failed: \(error).\(recovery) Retry globefix off.")
            }
            throw GlobeError("\(failure) Globe action restored. Agent is not running.")
        }
    }

    func disable(uninstall: Bool = false) throws {
        let lock = try files.commandLock()
        defer { withExtendedLifetime(lock) {} }
        try pause()
        if uninstall, try files.exists(files.paused) {
            try files.remove(files.binary)
            try files.remove(files.paused)
        }
        // Keep any unrelated user files. rmdir only removes an empty directory.
        if rmdir(files.directory.path) != 0 && errno != ENOTEMPTY {
            throw GlobeError("Cannot remove empty install directory: \(String(cString: strerror(errno)))")
        }
    }

    private func pause(keepConfiguration: Bool = true) throws {
        let original = try files.originalAction()
        let hasPlist = try files.exists(files.plist)
        let loaded = try agentStatus() != .absent
        guard let original else {
            guard !loaded && !hasPlist else {
                throw GlobeError("Missing saved Globe action at \(files.snapshot.path). Refusing to guess.")
            }
            return
        }
        if loaded {
            try command("/bin/launchctl", ["bootout", service]).check("launchctl bootout")
            for _ in 0..<pollAttempts {
                if try agentStatus() == .absent { break }
                usleep(50_000)
            }
            guard try agentStatus() == .absent else { throw GlobeError("Timed out stopping \(service).") }
        }

        // A bootout can return while the old process is still handling SIGTERM.
        let lock = try InstanceLock(files.snapshot, attempts: pollAttempts)
        defer { withExtendedLifetime(lock) {} }
        try fn.apply(original)
        try files.remove(files.ready)
        if hasPlist {
            if keepConfiguration {
                try files.replace(files.paused, with: files.plist)
            } else {
                try files.remove(files.plist)
            }
        }
        // Retain the recovery record on any error above.
        try files.remove(files.snapshot)
    }

    private func waitForReady() throws {
        for _ in 0..<pollAttempts {
            if let pid = files.readyPID(), try agentStatus() == .running(pid) { return }
            usleep(50_000)
        }
        throw GlobeError("Timed out waiting for the agent's event monitor. Run globefix doctor.")
    }

    private func previousMaxHold() throws -> TimeInterval? {
        for url in [files.plist, files.paused] where try files.exists(url) {
            let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
            guard let dict = plist as? [String: Any], dict["Label"] as? String == AgentFiles.label,
                  let args = dict["ProgramArguments"] as? [String], args.first == files.binary.path else {
                throw GlobeError("Unrecognized LaunchAgent at \(url.path).")
            }
            return try CLIOptions(Array(args.dropFirst())).maxHold
        }
        return nil
    }

    func makePlist(maxHold: TimeInterval?) throws -> Data {
        var args = [files.binary.path, "daemon"]
        if let maxHold {
            guard CLIOptions.validHold(maxHold) else { throw GlobeError("Invalid hold duration.") }
            args += ["--max-hold", String(maxHold)]
        }
        let plist: [String: Any] = [
            "Label": AgentFiles.label,
            "ProgramArguments": args,
            "RunAtLoad": true,
            "KeepAlive": ["Crashed": true],
            "ThrottleInterval": 5,
            "ProcessType": "Interactive",
            "LegacyTimers": true,
        ]
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }
}
