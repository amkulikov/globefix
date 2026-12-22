import Foundation

struct CLIOptions {
    let command: String
    var verbose = false
    var testGlobe = false
    var maxHold: TimeInterval?

    static func validHold(_ value: Double) -> Bool {
        value.isFinite && value > 0.05 && value <= 2
    }

    init(_ args: [String]) throws {
        command = args.first ?? "help"
        var rest = args.dropFirst().makeIterator()
        while let arg = rest.next() {
            switch arg {
            case "--test-globe" where command == "doctor":
                testGlobe = true
            case "--verbose", "-v":
                guard ["run", "daemon"].contains(command) else {
                    throw GlobeError("Unexpected option \(arg) for \(command).")
                }
                verbose = true
            case "--max-hold":
                guard ["run", "daemon", "install", "on", "enable"].contains(command),
                      maxHold == nil, let raw = rest.next(), let value = Double(raw), Self.validHold(value) else {
                    throw GlobeError("Use --max-hold once with a duration > 0.05 and ≤ 2 seconds.")
                }
                maxHold = value
            default:
                throw GlobeError("Unexpected argument \(arg). See globefix help.")
            }
        }
    }
}

@main
struct GlobeFixCLI {
    @MainActor
    static func main() {
        do {
            let options = try CLIOptions(Array(CommandLine.arguments.dropFirst()))
            let manager = LaunchAgentManager()
            switch options.command {
            case "run", "daemon":
                let session = try GlobeSession(manager: manager, foreground: options.command == "run")
                let daemon = GlobeDaemon(
                    session: session,
                    maxHoldDuration: options.maxHold,
                    verbose: options.verbose
                )
                daemon.run()
            case "doctor":
                exit(try manager.doctor(testGlobe: options.testGlobe))
            case "install", "on", "enable":
                try manager.install(maxHold: options.maxHold)
                print("OK: globefix is ready.\nBinary: \(manager.files.binary.path)")
            case "off", "disable":
                try manager.disable()
                print("OK: globefix is off.")
            case "uninstall", "rollback":
                try manager.disable(uninstall: true)
                print("OK: globefix uninstalled.")
            case "status":
                try manager.status()
            case "help", "-h", "--help":
                printUsage()
            default:
                throw GlobeError("Unknown command \(options.command). See globefix help.")
            }
        } catch {
            fputs("ERROR: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func printUsage() {
        print("""
        globefix — switch keyboard layouts with a short Globe/Fn tap

        Usage:
          globefix run [--verbose] [--max-hold SEC]   Test in foreground (Ctrl+C rolls back)
          globefix doctor [--test-globe]               Inspect SPIs, layouts and event delivery
          globefix install [--max-hold SEC]           Install or update the LaunchAgent
          globefix status                             Show LaunchAgent and Fn key state
          globefix off                                Pause across logins and restore Globe
          globefix on [--max-hold SEC]                Resume with the saved or supplied threshold
          globefix uninstall                          Remove the agent and restore Globe

        SEC must be greater than 0.05 and at most 2 (default 0.40).
        """)
    }
}
