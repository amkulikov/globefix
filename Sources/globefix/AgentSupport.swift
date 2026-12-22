import Foundation

struct GlobeError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

protocol FnPreference {
    var canControlFnUsage: Bool { get }
    func getFnUsageType() -> Int32?
    func setFnUsageType(_ value: Int32) -> Bool
}

extension PrivateSPI: FnPreference {}

extension FnPreference {
    func currentAction() throws -> Int32 {
        guard let value = getFnUsageType(), (0...3).contains(value) else {
            throw GlobeError("Cannot determine the current Globe action. Check System Settings → Keyboard.")
        }
        return value
    }

    func apply(_ value: Int32) throws {
        if getFnUsageType() == value { return }
        guard setFnUsageType(value), getFnUsageType() == value else {
            throw GlobeError("Could not confirm AppleFnUsageType=\(value).")
        }
        if !canControlFnUsage {
            fputs("WARNING: preference saved. Log out and back in for the change to take effect.\n", stderr)
        }
    }
}

struct CommandResult {
    let status: Int32
    let output: String

    func check(_ command: String) throws {
        if status != 0 {
            throw GlobeError("\(command) exited with \(status). \(output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    static func run(_ path: String, _ args: [String]) throws -> Self {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        // Drain while the child runs, even when stdout and stderr fill the pipe.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return Self(status: proc.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }
}

enum AgentStatus: Equatable {
    case absent, loaded, running(pid_t)

    init(_ result: CommandResult) throws {
        // launchctl print returns 113 for a missing service in an existing domain.
        if result.status == 113 {
            self = .absent
            return
        }
        try result.check("launchctl print")
        for line in result.output.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count == 3, fields[0] == "pid", fields[1] == "=",
               let pid = pid_t(fields[2]), pid > 0 {
                self = .running(pid)
                return
            }
        }
        self = .loaded
    }
}

/// A nonblocking lock on a stable inode. The kernel releases it even after a crash.
final class InstanceLock {
    private let descriptor: Int32

    init(_ url: URL, attempts: Int = 1) throws {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw GlobeError("Cannot open \(url.path): \(String(cString: strerror(errno)))") }
        for attempt in 0..<attempts {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                descriptor = fd
                return
            }
            guard errno == EWOULDBLOCK else {
                let message = String(cString: strerror(errno))
                close(fd)
                throw GlobeError("Cannot lock \(url.path): \(message)")
            }
            if attempt + 1 < attempts { usleep(50_000) }
        }
        close(fd)
        throw GlobeError("Another globefix instance is active. Stop it before retrying.")
    }

    deinit { close(descriptor) }
}

struct AgentFiles {
    static let label = "local.globefix"
    let home: URL

    var directory: URL { home.appendingPathComponent(".local/share/globefix", isDirectory: true) }
    var binary: URL { directory.appendingPathComponent("globefix") }
    var snapshot: URL { directory.appendingPathComponent("original_fn_usage") }
    var ready: URL { directory.appendingPathComponent("ready.pid") }
    var paused: URL { directory.appendingPathComponent("paused.plist") }
    var plist: URL { home.appendingPathComponent("Library/LaunchAgents/\(Self.label).plist") }

    func commandLock() throws -> InstanceLock {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try InstanceLock(directory)
    }

    func originalAction() throws -> Int32? {
        guard try exists(snapshot) else { return nil }
        let text = try String(contentsOf: snapshot, encoding: .utf8)
        guard let action = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              (0...3).contains(action) else {
            throw GlobeError("Invalid saved Globe action in \(snapshot.path). Expected 0, 1, 2 or 3.")
        }
        return action
    }

    func saveAction(_ value: Int32) throws {
        try "\(value)\n".write(to: snapshot, atomically: true, encoding: .utf8)
    }

    func readyPID() -> pid_t? {
        guard let text = try? String(contentsOf: ready, encoding: .utf8) else { return nil }
        return pid_t(text)
    }

    func exists(_ file: URL) throws -> Bool {
        var info = stat()
        if lstat(file.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw GlobeError("Cannot inspect \(file.path): \(String(cString: strerror(errno)))")
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw GlobeError("Expected a regular file at \(file.path).")
        }
        return true
    }

    // Never recurse into a directory, even if it has the name of a managed file.
    func remove(_ file: URL) throws {
        if unlink(file.path) != 0 && errno != ENOENT {
            throw GlobeError("Cannot remove \(file.path): \(String(cString: strerror(errno)))")
        }
    }

    func replace(_ target: URL, with source: URL) throws {
        guard rename(source.path, target.path) == 0 else {
            throw GlobeError("Cannot replace \(target.path): \(String(cString: strerror(errno)))")
        }
    }
}
