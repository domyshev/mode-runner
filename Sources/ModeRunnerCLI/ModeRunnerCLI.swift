import Darwin
import Foundation
import ModeRunnerCore

@main
enum ModeRunnerCLI {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.count == 2, arguments[0] == "--mode-runner-worker" {
            await ModeRunWorker.run(at: URL(fileURLWithPath: arguments[1]))
            return
        }

        do {
            if arguments.isEmpty || arguments == ["--help"] || arguments == ["-h"] {
                print(Options.usage)
                return
            }
            let options = try Options(arguments)
            let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
            let controller = try CLIController(configurationURL: options.configurationURL, executable: executable)
            try await controller.run(options)
        } catch {
            diagnostic(error.localizedDescription)
            let code: Int32
            switch error {
            case is CLIUsageError: code = 2
            case CLIError.configuration, CLIError.unknownID: code = 3
            case CLIError.timeout: code = 5
            case ModeRuntimeError.busy: code = 6
            default: code = 4
            }
            exit(code)
        }
    }
}

func diagnostic(_ message: String) {
    FileHandle.standardError.write(Data("mode-runner: \(message)\n".utf8))
}

struct CLIUsageError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { "\(message). See mode-runner --help" }
}

struct Options {
    enum Command: String { case list, start, status, logs, restart, stop }
    let command: Command
    let projectID: String?
    let modeID: String?
    let configurationURL: URL
    let json: Bool
    let wait: Bool
    let timeout: Double
    let tail: Int

    static let usage = """
    Usage: mode-runner [--config FILE] COMMAND [OPTIONS]

      list                         List configured projects and modes
      start PROJECT MODE           Start a mode or fill in missing processes
      status PROJECT               Show process status and service readiness
      logs PROJECT [--tail N]       Show the last N lines per script (default: 100)
      restart PROJECT MODE         Stop and start a mode
      stop PROJECT                 Stop the project's processes

      --json                       Write versioned JSON to stdout
      --wait                       Wait for start or restart to be ready
      --timeout SECONDS            Readiness timeout with --wait (default: 30)
    """

    init(_ arguments: [String]) throws {
        var config: String?
        var json = false
        var wait = false
        var timeout: Double?
        var tail: Int?
        var positional: [String] = []
        var index = 0
        while index < arguments.count {
            let option = arguments[index]
            index += 1
            if option == "--" { positional.append(contentsOf: arguments[index...]); break }
            switch option {
            case "--json" where !json: json = true
            case "--wait" where !wait: wait = true
            case "--config", "--timeout", "--tail":
                guard index < arguments.count, !arguments[index].hasPrefix("--") else {
                    throw CLIUsageError("Missing value for \(option)")
                }
                let value = arguments[index]
                index += 1
                switch option {
                case "--config" where config == nil: config = value
                case "--timeout" where timeout == nil:
                    guard let seconds = Double(value), seconds > 0, seconds <= 86_400 else {
                        throw CLIUsageError("--timeout requires a duration greater than 0 and at most 86400 seconds")
                    }
                    timeout = seconds
                case "--tail" where tail == nil:
                    guard let lines = Int(value), (0...100_000).contains(lines) else {
                        throw CLIUsageError("--tail requires an integer from 0 to 100000")
                    }
                    tail = lines
                default: throw CLIUsageError("Duplicate option \(option)")
                }
            default:
                guard !option.hasPrefix("-") else { throw CLIUsageError("Unknown or duplicate option \(option)") }
                positional.append(option)
            }
        }
        guard let first = positional.first, let command = Command(rawValue: first) else {
            throw CLIUsageError("Expected a command")
        }
        let starts = command == .start || command == .restart
        let arity = command == .list ? 1 : starts ? 3 : 2
        guard positional.count == arity else { throw CLIUsageError("Incorrect arguments for \(first)") }
        guard !wait || starts else { throw CLIUsageError("--wait requires start or restart") }
        guard timeout == nil || wait else { throw CLIUsageError("--timeout requires --wait") }
        guard tail == nil || command == .logs else { throw CLIUsageError("--tail requires logs") }

        self.command = command
        self.projectID = positional.dropFirst().first
        self.modeID = positional.dropFirst(2).first
        self.configurationURL = config.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? ConfigurationLoader.selectedURL(defaults: UserDefaults(suiteName: "dev.domyshev.mode-runner") ?? .standard)
        self.json = json
        self.wait = wait
        self.timeout = timeout ?? 30
        self.tail = tail ?? 100
    }
}
