import Foundation
import ModeRunnerCore

enum CLIError: LocalizedError {
    case configuration(String)
    case unknownID(String)
    case lifecycle(String)
    case timeout(String)

    var errorDescription: String? {
        switch self {
        case let .configuration(message), let .unknownID(message), let .lifecycle(message), let .timeout(message): message
        }
    }
}

struct CLIController {
    private let configuration: RunnerConfiguration
    private let configurationURL: URL
    private let runtime: ModeRuntime

    init(configurationURL: URL, executable: URL) throws {
        self.configurationURL = configurationURL.standardizedFileURL
        do { configuration = try ConfigurationLoader().load(from: configurationURL) }
        catch { throw CLIError.configuration("\(configurationURL.path): \(error.localizedDescription)") }
        runtime = ModeRuntime(configurationURL: configurationURL, executable: executable)
    }

    func run(_ options: Options) async throws {
        if options.command == .list {
            let projects = configuration.tabs.map { tab in
                ProjectListing(id: tab.id, title: tab.title, modes: tab.buttons.filter { $0.source == nil }.map {
                    ModeListing(id: $0.id, title: $0.title, scriptIDs: $0.scripts.map(\.id))
                })
            }
            try emit(ListResponse(configuration: configurationURL.path, projects: projects), asJSON: options.json) {
                for project in projects {
                    print("\(project.id)\t\(project.title)")
                    for mode in project.modes { print("  \(mode.id)\t\(mode.title)") }
                }
            }
            return
        }
        guard let id = options.projectID, let tab = configuration.tabs.first(where: { $0.id == id }) else {
            throw CLIError.unknownID("Unknown project '\(options.projectID ?? "")'")
        }
        switch options.command {
        case .list: return
        case .logs:
            try logs(for: tab, options: options)
        case .status:
            try await showStatus(for: tab, options: options)
        case .stop:
            try await stop(tab)
            try await showStatus(for: tab, options: options)
        case .start, .restart:
            guard let mode = tab.buttons.first(where: { $0.id == options.modeID && $0.source == nil }) else {
                throw CLIError.unknownID("Unknown mode '\(options.modeID ?? "")' in project '\(tab.id)'")
            }
            let runs = try await activate(mode, in: tab, restart: options.command == .restart)
            let ready = options.wait ? try await wait(for: runs, timeout: options.timeout) : [:]
            try await showStatus(for: tab, options: options, selectedMode: mode.id, confirmedReady: ready)
        }
    }

    private func inventory(for tab: RunnerTab) throws -> [ScriptEntry] {
        let inventory = try runtime.latestRuns().map { ($0, try runtime.state(of: $0)) }
        let managed = Dictionary(uniqueKeysWithValues: inventory.map { ($0.0.key, $0) })
        let snapshot = configuration.canDiscoverProcesses ? DiscoveredProcess.snapshot() : []
        let discovery = ModeDiscovery.discover(in: configuration, snapshot: snapshot,
                                               excluding: Set(inventory.compactMap { $0.1.identity }))
        var entries = tab.buttons.filter { $0.source == nil }.flatMap { mode in
            mode.scripts.map { script in
                let key = ModeScriptKey(projectID: tab.id, modeID: mode.id, scriptID: script.id)
                let (run, state) = managed[key].map { (Optional($0.0), $0.1) } ?? (nil, .init(.notRunning))
                let external = discovery.matches[key]
                return ScriptEntry(key: key, script: script, policy: mode.onDeactivate, run: run, state: state,
                                   external: external, ambiguous: discovery.ambiguous.contains(key))
            }
        }
        // Keep ownership of live processes whose mode or script was removed from YAML.
        let keys = Set(entries.map(\.key))
        for (run, state) in inventory where run.key.projectID == tab.id && !keys.contains(run.key) {
            entries.append(ScriptEntry(key: run.key, script: run.script, policy: run.policy, run: run, state: state,
                                       external: nil, ambiguous: false))
        }
        return entries
    }

    private func activate(_ mode: RunnerMode, in tab: RunnerTab, restart: Bool) async throws -> [ScriptEntry] {
        let lock = try await runtime.lock()
        defer { lock.unlock() }
        var entries = try inventory(for: tab)
        try checkAmbiguity(entries)
        let ports = Set(mode.scripts.compactMap { configuredLocalURL(for: $0)?.port })
        for pinned in try runtime.latestRuns() where runtime.isPinned(pinned) {
            guard pinned.key.projectID != tab.id || pinned.key.modeID != mode.id else { continue }
            if let port = configuredLocalURL(for: pinned.script)?.port,
               ports.contains(port), try runtime.state(of: pinned).status.isActive {
                throw CLIError.lifecycle("Port \(port) is used by pinned process '\(pinned.key.projectID)/\(pinned.key.scriptID)'")
            }
        }
        let stopping = entries.filter { entry in
            guard entry.status.isActive else { return false }
            if entry.key.modeID == mode.id {
                return restart || !mode.scripts.contains { $0.id == entry.key.scriptID }
            }
            return entry.run.map(runtime.isPinned) != true
        }
        try await stop(stopping)

        entries = try inventory(for: tab)
        try checkAmbiguity(entries)
        if restart, let remaining = entries.first(where: { $0.key.modeID == mode.id && $0.status.isActive }) {
            throw CLIError.lifecycle("Could not replace '\(remaining.script.id)' because it is still running")
        }
        var started: [ScriptEntry] = []
        for script in mode.scripts {
            guard let entry = entries.first(where: { $0.key.modeID == mode.id && $0.key.scriptID == script.id }) else { continue }
            if entry.status.isActive { started.append(entry); continue }
            let run = try await runtime.start(key: entry.key, script: script, policy: mode.onDeactivate)
            let state = try runtime.state(of: run)
            switch state.status {
            case .failed(let message): throw CLIError.lifecycle("Could not start '\(script.id)': \(message)")
            case .unobservedExit: throw CLIError.lifecycle("Could not observe startup of '\(script.id)'")
            default: break
            }
            started.append(ScriptEntry(key: entry.key, script: script, policy: mode.onDeactivate,
                                       run: run, state: state, external: nil, ambiguous: false))
        }
        return started
    }

    private func stop(_ tab: RunnerTab) async throws {
        let lock = try await runtime.lock()
        defer { lock.unlock() }
        let entries = try inventory(for: tab)
        try checkAmbiguity(entries)
        try await stop(entries.filter { $0.status.isActive })
    }

    private func stop(_ entries: [ScriptEntry]) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for entry in entries {
                group.addTask {
                    if let external = entry.external, !entry.state.status.isActive {
                        try await stopDiscovered(external.identity, policy: entry.policy, title: entry.script.title)
                    } else if let run = entry.run {
                        try await runtime.stop(run)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    private func checkAmbiguity(_ entries: [ScriptEntry]) throws {
        if let entry = entries.first(where: \.ambiguous) {
            throw CLIError.lifecycle("Ambiguous process ownership for '\(entry.key.modeID)/\(entry.key.scriptID)'")
        }
    }

    private func wait(for entries: [ScriptEntry], timeout: Double) async throws -> [ModeScriptKey: ProcessIdentity] {
        let deadline = ContinuousClock.now + .seconds(timeout)
        let processGrace = ContinuousClock.now + .seconds(min(0.2, timeout / 2))
        repeat {
            // Validate the specific generation started by this command, including after each probe.
            let before = try entries.map(refresh)
            try ensureLive(before)
            let remaining = ContinuousClock.now.duration(to: deadline)
            let readiness = await probe(before, timeout: min(1, remaining.secondsValue))
            let after = try entries.map(refresh)
            try ensureLive(after)
            if before.allSatisfy({ if case .running = $0.status { true } else { false } }),
               after.allSatisfy({ if case .running = $0.status { true } else { false } }),
               readiness.allSatisfy({ $0 == .ready || $0 == .unchecked }),
               ContinuousClock.now >= processGrace,
               ContinuousClock.now <= deadline {
                return Dictionary(uniqueKeysWithValues: zip(after, readiness).compactMap { entry, readiness in
                    guard readiness == .ready, let identity = entry.identity else { return nil }
                    return (entry.key, identity)
                })
            }
            if ContinuousClock.now >= deadline { break }
            try await Task.sleep(until: min(deadline, ContinuousClock.now + .milliseconds(100)), clock: .continuous)
        } while ContinuousClock.now < deadline
        throw CLIError.timeout("Timed out after \(timeout) seconds waiting for mode readiness")
    }

    private func refresh(_ entry: ScriptEntry) throws -> ScriptEntry {
        var updated = entry
        if let run = entry.run, entry.external == nil || entry.state.status.isActive {
            updated.state = try runtime.state(of: run)
        }
        return updated
    }

    private func ensureLive(_ entries: [ScriptEntry]) throws {
        if let stopped = entries.first(where: { !$0.status.isActive || $0.status == .stopping }) {
            throw CLIError.lifecycle("Process '\(stopped.script.id)' stopped before mode readiness")
        }
    }

    private func showStatus(for tab: RunnerTab, options: Options, selectedMode: String? = nil,
                            confirmedReady: [ModeScriptKey: ProcessIdentity]? = nil) async throws {
        let inventory = try inventory(for: tab)
        let readiness: [Readiness]
        if let confirmedReady {
            readiness = inventory.map { entry in
                guard entry.script.readyURL != nil else { return .unchecked }
                if let identity = entry.identity, confirmedReady[entry.key] == identity { return .ready }
                return .pending
            }
        } else {
            readiness = await probe(inventory, timeout: 1)
        }
        let entries = try inventory.map(refresh)
        let processes = zip(entries, readiness).map { entry, result in
            let status = entry.status
            let readiness = status.pid == nil && result == .ready ? .pending : result
            return ProcessReport(
                modeID: entry.key.modeID, scriptID: entry.key.scriptID, title: entry.script.title,
                processState: status.label, readiness: readiness, readyURL: entry.script.readyURL,
                pid: status.pid, exitCode: status.exitCode, signal: status.signal, message: status.message,
                origin: entry.origin, pinned: entry.run.map(runtime.isPinned) ?? false, ambiguous: entry.ambiguous
            )
        }
        let active = Set(entries.filter { $0.status.isActive }.map(\.key.modeID)).sorted()
        let response = StatusResponse(configuration: configurationURL.path, projectID: tab.id, modeID: selectedMode,
                                      activeModeIDs: active, processes: processes)
        try emit(response, asJSON: options.json) {
            for process in processes {
                let pid = process.pid.map { " (PID \($0))" } ?? ""
                print("\(process.modeID)/\(process.scriptID)\t\(process.processState)\(pid)\t\(process.readiness.rawValue)")
            }
        }
    }

    private func logs(for tab: RunnerTab, options: Options) throws {
        let entries = try inventory(for: tab)
        let logs = try entries.compactMap { entry -> LogReport? in
            if let run = entry.run, entry.origin == "managed" {
                let data = try runtime.output(of: run).data
                let lines = data.split(separator: 10, omittingEmptySubsequences: false)
                let end = data.last == 10 ? lines.dropLast() : lines[...]
                let text = end.suffix(options.tail).map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
                return LogReport(modeID: entry.key.modeID, scriptID: entry.key.scriptID, captured: true, text: text)
            }
            if entry.external != nil {
                return LogReport(modeID: entry.key.modeID, scriptID: entry.key.scriptID, captured: false, text: "")
            }
            return nil
        }
        try emit(LogsResponse(configuration: configurationURL.path, projectID: tab.id, logs: logs), asJSON: options.json) {
            for log in logs {
                if log.captured {
                    guard options.tail > 0 else { continue }
                    print("==> \(log.modeID)/\(log.scriptID) <==")
                    if !log.text.isEmpty { print(log.text) }
                } else {
                    diagnostic("Output was not captured for adopted process '\(log.modeID)/\(log.scriptID)'")
                }
            }
        }
    }

    private func probe(_ entries: [ScriptEntry], timeout: Double) async -> [Readiness] {
        await withTaskGroup(of: (Int, Readiness).self) { group in
            for (index, entry) in entries.enumerated() {
                group.addTask { (index, await Readiness.check(url: entry.script.readyURL.flatMap { URL(string: $0) }, status: entry.status, timeout: timeout)) }
            }
            var result = [Readiness](repeating: .unchecked, count: entries.count)
            for await (index, readiness) in group { result[index] = readiness }
            return result
        }
    }
}

private struct ScriptEntry: Sendable {
    let key: ModeScriptKey
    let script: RunnerScript
    let policy: DeactivationPolicy
    let run: ManagedRun?
    var state: ManagedRunState
    let external: DiscoveredProcess?
    let ambiguous: Bool

    var status: ProcessStatus {
        if !state.status.isActive, let external { return external.identity.isAlive ? .running(pid: external.identity.pid) : .unobservedExit }
        return state.status
    }

    var identity: ProcessIdentity? {
        if state.status.isActive { return state.identity }
        return external?.identity
    }

    var origin: String? {
        if !state.status.isActive, external != nil { return "adopted" }
        return run == nil ? nil : "managed"
    }
}

private extension Duration {
    var secondsValue: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

private enum Readiness: String, Encodable, Sendable {
    case unchecked, pending, ready

    static func check(url: URL?, status: ProcessStatus, timeout: Double) async -> Self {
        guard let url else { return .unchecked }
        guard case .running = status, timeout > 0 else { return .pending }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (_, response) = try await session.bytes(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return .pending }
            return .ready
        } catch { return .pending }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private func emit<T: Encodable>(_ response: T, asJSON: Bool, plain: () -> Void) throws {
    if asJSON {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(response)
        data.append(10)
        FileHandle.standardOutput.write(data)
    } else { plain() }
}

private struct ListResponse: Encodable {
    let version = 1
    let configuration: String
    let projects: [ProjectListing]
}
private struct ProjectListing: Encodable {
    let id: String
    let title: String
    let modes: [ModeListing]
}
private struct ModeListing: Encodable {
    let id: String
    let title: String
    let scriptIDs: [String]
}
private struct StatusResponse: Encodable {
    let version = 1
    let configuration: String
    let projectID: String
    let modeID: String?
    let activeModeIDs: [String]
    let processes: [ProcessReport]
}
private struct ProcessReport: Encodable {
    let modeID: String
    let scriptID: String
    let title: String
    let processState: String
    let readiness: Readiness
    let readyURL: String?
    let pid: Int32?
    let exitCode: Int32?
    let signal: Int32?
    let message: String?
    let origin: String?
    let pinned: Bool
    let ambiguous: Bool
}
private struct LogsResponse: Encodable {
    let version = 1
    let configuration: String
    let projectID: String
    let logs: [LogReport]
}
private struct LogReport: Encodable {
    let modeID: String
    let scriptID: String
    let captured: Bool
    let text: String
}

private extension ProcessStatus {
    var label: String {
        switch self {
        case .notRunning: "not_running"
        case .starting: "starting"
        case .running: "running"
        case .stopping: "stopping"
        case .exited: "exited"
        case .signalled: "signalled"
        case .failed: "failed"
        case .unobservedExit: "unobserved_exit"
        }
    }
    var pid: Int32? { if case let .running(pid) = self { pid } else { nil } }
    var exitCode: Int32? { if case let .exited(code) = self { code } else { nil } }
    var signal: Int32? { if case let .signalled(signal) = self { signal } else { nil } }
    var message: String? { if case let .failed(message) = self { message } else { nil } }
}
