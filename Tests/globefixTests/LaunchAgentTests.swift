import Foundation
import Testing
@testable import globefix

private final class TestPreference: FnPreference {
    var value: Int32? = 2
    var canControlFnUsage = true
    var refuseWrite = false
    var ignoreWrite = false
    var writes: [Int32] = []

    func getFnUsageType() -> Int32? { value }
    func setFnUsageType(_ value: Int32) -> Bool {
        writes.append(value)
        if refuseWrite { return false }
        if !ignoreWrite { self.value = value }
        return true
    }
}

/// Only launchctl, codesign, input sources and the preference are fakes. Exercise
/// real files, property lists, locking and atomic renames in a unique home.
@MainActor
private final class AgentFixture {
    let files = AgentFiles(home: FileManager.default.temporaryDirectory
        .appendingPathComponent("globefix & test \(UUID().uuidString)", isDirectory: true))
    let fn = TestPreference()
    var failingCommand: String?
    var running = false
    var acknowledge = true
    var stalePID = false
    var ignoreBootout = false
    var session: GlobeSession?
    var source: URL { files.home.appendingPathComponent("test executable") }
    var manager: LaunchAgentManager {
        LaunchAgentManager(files: files, fn: fn, command: execute, sourceCount: { 2 }, pollAttempts: 1)
    }

    init() throws {
        try FileManager.default.createDirectory(at: files.home, withIntermediateDirectories: true)
        try writeSource("first")
    }

    func cleanUp() { try? FileManager.default.removeItem(at: files.home) }

    func writeSource(_ payload: String) throws {
        try payload.write(to: source, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.path)
    }

    func install(_ hold: Double? = nil) throws {
        try manager.install(maxHold: hold, executable: source)
    }

    func execute(_ path: String, _ args: [String]) throws -> CommandResult {
        if args[0] == failingCommand { return CommandResult(status: 5, output: "forced failure") }
        if path == "/usr/bin/codesign" { return CommandResult(status: 0, output: "") }
        guard path == "/bin/launchctl" else { throw GlobeError("Unexpected command") }
        switch args[0] {
        case "print":
            if !running { return CommandResult(status: 113, output: "") }
            return CommandResult(status: 0, output: "state = running\n\tpid = \(getpid())\n")
        case "bootstrap":
            running = true
            if acknowledge {
                session = try GlobeSession(manager: manager, foreground: false)
                try session?.activate()
                if stalePID { try "7".write(to: files.ready, atomically: true, encoding: .utf8) }
            }
        case "bootout":
            if !ignoreBootout {
                // launchctl can succeed even if the daemon could not restore Fn.
                try? session?.finish()
                session = nil
                running = false
            }
        default:
            throw GlobeError("Unexpected launchctl command")
        }
        return CommandResult(status: 0, output: "")
    }
}

@Suite("LaunchAgent lifecycle")
@MainActor
struct LaunchAgentTests {
    @Test(arguments: [Int32(0), 1, 2, 3])
    func roundTrip(_ original: Int32) throws {
        let f = try AgentFixture()
        defer { f.cleanUp() }
        f.fn.value = original
        try f.install(0.35001)
        #expect(f.running)
        #expect(f.fn.value == 0)
        #expect(try f.files.originalAction() == original)
        #expect(throws: GlobeError.self) { try GlobeSession(manager: f.manager, foreground: true) }
        try f.manager.disable()
        #expect(!f.running)
        #expect(f.fn.value == original)
        #expect(try !f.files.exists(f.files.plist))
        #expect(try f.files.exists(f.files.paused))
        #expect(try f.files.originalAction() == nil)

        // Manual changes during a pause become the new baseline. Resume from the
        // installed binary, preserving the threshold and paths containing '&'.
        f.fn.value = 3
        try f.manager.disable()
        #expect(f.fn.value == 3)
        try f.manager.install(maxHold: nil, executable: f.files.binary)
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: f.files.plist), format: nil)
        let args = (plist as? [String: Any])?["ProgramArguments"] as? [String]
        #expect(args == [f.files.binary.path, "daemon", "--max-hold", "0.35001"])
        #expect(try f.files.originalAction() == 3)
        try f.manager.disable(uninstall: true)
        #expect(!f.running)
        #expect(f.fn.value == 3)
        #expect(!FileManager.default.fileExists(atPath: f.files.directory.path))
    }

    @Test(arguments: [Int32(0), 1, 2, 3])
    func foregroundSession(_ original: Int32) throws {
        let f = try AgentFixture()
        defer { f.cleanUp() }
        f.fn.value = original
        let session = try GlobeSession(manager: f.manager, foreground: true)
        #expect(f.fn.writes.isEmpty)
        try session.activate()
        #expect(f.fn.value == 0)
        #expect(throws: GlobeError.self) { try GlobeSession(manager: f.manager, foreground: true) }
        #expect(throws: GlobeError.self) { try f.install() }
        try session.finish()
        #expect(f.fn.value == original)
        #expect(try f.files.originalAction() == nil)
    }

    @Test func noInstallAndNoCleanupOfUnrelatedFiles() throws {
        let f = try AgentFixture()
        defer { f.cleanUp() }
        try f.manager.disable()
        try f.manager.disable(uninstall: true)
        #expect(f.fn.writes.isEmpty)
        try f.install()
        let other = f.files.directory.appendingPathComponent("notes")
        try "keep".write(to: other, atomically: true, encoding: .utf8)
        try f.manager.disable(uninstall: true)
        try f.manager.disable(uninstall: true)
        #expect(try String(contentsOf: other, encoding: .utf8) == "keep")
        #expect(try !f.files.exists(f.files.binary))
    }

    @Test(arguments: ["-s", "--verify", "print"])
    func preparationFailureKeepsRunningAgent(_ command: String) throws {
        let f = try AgentFixture()
        defer { f.cleanUp() }
        try f.install()
        try f.writeSource("second")
        f.failingCommand = command
        #expect(throws: GlobeError.self) { try f.install() }
        #expect(f.running)
        #expect(f.fn.value == 0)
        #expect(try String(contentsOf: f.files.binary, encoding: .utf8) == "first")
        #expect(try f.files.originalAction() == 2)
    }

    @Test func failedUpgradeLeavesPreviousBinaryPaused() throws {
        let f = try AgentFixture()
        defer { f.cleanUp() }
        try f.install(0.35)
        try f.writeSource("second")
        f.failingCommand = "bootstrap"
        #expect(throws: GlobeError.self) { try f.install(0.5) }
        #expect(!f.running)
        #expect(f.fn.value == 2)
        #expect(try !f.files.exists(f.files.plist))
        #expect(try f.files.exists(f.files.paused))
        #expect(try String(contentsOf: f.files.binary, encoding: .utf8) == "first")
        f.failingCommand = nil
        try f.manager.install(maxHold: nil, executable: f.files.binary)
        #expect(f.running)
    }

    @Test(arguments: ["no-ack", "stale", "bootstrap", "fn"])
    func startupFailureRollsBack(_ failure: String) throws {
        let f = try AgentFixture()
        defer { f.cleanUp() }
        f.acknowledge = failure != "no-ack"
        f.stalePID = failure == "stale"
        f.failingCommand = failure
        f.fn.ignoreWrite = failure == "fn"
        #expect(throws: GlobeError.self) { try f.install() }
        #expect(!f.running)
        #expect(f.fn.value == 2)
        #expect(try !f.files.exists(f.files.plist))
        #expect(try !f.files.exists(f.files.binary))
        #expect(try f.files.originalAction() == nil)
    }

    @Test(arguments: ["bootout", "timeout", "print", "write", "readback"])
    func failedUninstallCanBeRetried(_ failure: String) throws {
        let f = try AgentFixture()
        defer { f.cleanUp() }
        try f.install()
        f.failingCommand = failure
        f.ignoreBootout = failure == "timeout"
        f.fn.refuseWrite = failure == "write"
        f.fn.ignoreWrite = failure == "readback"
        #expect(throws: GlobeError.self) { try f.manager.disable(uninstall: true) }
        #expect(try f.files.originalAction() == 2)
        #expect(try f.files.exists(f.files.binary))
        #expect(f.fn.value == 0)
        f.failingCommand = nil
        f.ignoreBootout = false
        f.fn.refuseWrite = false
        f.fn.ignoreWrite = false
        try f.manager.disable(uninstall: true)
        #expect(f.fn.value == 2)
        #expect(!f.running)
    }

    @Test func unreadableOriginalDoesNotGuess() throws {
        let f = try AgentFixture()
        defer { f.cleanUp() }
        f.fn.value = nil
        #expect(throws: GlobeError.self) { try f.install() }
        #expect(f.fn.writes.isEmpty)
        f.fn.value = 1
        try f.install()
        try "oops".write(to: f.files.snapshot, atomically: true, encoding: .utf8)
        #expect(throws: GlobeError.self) { try f.manager.disable() }
        try f.files.remove(f.files.snapshot)
        #expect(throws: GlobeError.self) { try f.manager.disable(uninstall: true) }
        #expect(f.running)
        #expect(f.fn.value == 0)
    }

    @Test func interruptedForegroundRecoversViaOff() throws {
        let f = try AgentFixture()
        defer { f.cleanUp() }
        do {
            let session = try GlobeSession(manager: f.manager, foreground: true)
            try session.activate()
            // Simulate a process exiting without running the signal handler.
        }
        #expect(f.fn.value == 0)
        #expect(try f.files.originalAction() == 2)
        try f.manager.disable()
        #expect(f.fn.value == 2)
        #expect(try f.files.originalAction() == nil)
    }

    @Test func liveToggleUnavailable() throws {
        let f = try AgentFixture()
        defer { f.cleanUp() }
        f.fn.canControlFnUsage = false
        #expect(throws: GlobeError.self) { try f.install() }
        #expect(f.fn.writes.isEmpty)
        f.fn.value = 0
        try f.install()
        try f.manager.disable(uninstall: true)
        #expect(f.fn.writes.isEmpty)
    }

    @Test func unknownBinaryIsNotOverwrittenOrDeleted() throws {
        let f = try AgentFixture()
        defer { f.cleanUp() }
        try FileManager.default.createDirectory(at: f.files.directory, withIntermediateDirectories: true)
        try "unowned".write(to: f.files.binary, atomically: true, encoding: .utf8)
        #expect(throws: GlobeError.self) { try f.install() }
        try f.manager.disable(uninstall: true)
        #expect(try String(contentsOf: f.files.binary, encoding: .utf8) == "unowned")
    }

    @Test func loginAndDuplicateDaemon() throws {
        let f = try AgentFixture()
        defer { f.cleanUp() }
        try f.install()
        #expect(throws: GlobeError.self) { try GlobeSession(manager: f.manager, foreground: false) }
        try f.session?.finish()
        f.session = nil
        #expect(f.fn.value == 2)
        #expect(f.files.readyPID() == nil)
        f.session = try GlobeSession(manager: f.manager, foreground: false)
        try f.session?.activate()
        #expect(f.files.readyPID() == getpid())
        #expect(f.fn.value == 0)
        try f.manager.disable()
        #expect(f.fn.value == 2)
    }
}
