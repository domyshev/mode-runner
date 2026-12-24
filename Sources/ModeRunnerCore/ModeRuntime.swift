import CryptoKit
import Darwin
import Foundation

public struct ModeScriptKey: Codable, Hashable, Sendable {
    public let projectID: String
    public let modeID: String
    public let scriptID: String

    public init(projectID: String, modeID: String, scriptID: String) {
        self.projectID = projectID
        self.modeID = modeID
        self.scriptID = scriptID
    }
}

public struct ManagedRun: Codable, Equatable, Sendable {
    public let id: UUID
    public let key: ModeScriptKey
    public let script: RunnerScript
    public let policy: DeactivationPolicy
    public let createdAt: Date
}

public struct ManagedRunState: Codable, Equatable, Sendable {
    public let status: ProcessStatus
    public let identity: ProcessIdentity?

    public init(_ status: ProcessStatus, identity: ProcessIdentity? = nil) {
        self.status = status
        self.identity = identity
    }
}

public enum ModeRuntimeError: LocalizedError {
    case busy
    case conflict(String)
    case stopping(String)
    case system(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .busy: "Another Mode Runner operation is in progress"
        case .conflict(let message), .stopping(let message): message
        case let .system(operation, code): "\(operation): \(String(cString: strerror(code)))"
        }
    }
}

/// A configuration-scoped registry. Clients hold its lock across mode mutations.
/// A worker's inherited lease covers the entire interval from spawn to final status.
public struct ModeRuntime: Sendable {
    public let directory: URL
    private let executable: URL

    public static var root: URL {
        if let path = ProcessInfo.processInfo.environment["MODE_RUNNER_RUNTIME_DIR"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return ConfigurationLoader.defaultDirectory.appending(path: "runtime-v1")
    }

    public init(configurationURL: URL, executable: URL, root: URL = Self.root) {
        let path = configurationURL.standardizedFileURL.resolvingSymlinksInPath().path
        self.directory = root.appending(path: Self.digest(Data(path.utf8)), directoryHint: .isDirectory)
        self.executable = executable
    }

    public func lock() async throws -> ModeRuntimeLock {
        try makePrivateDirectory(directory)
        let url = directory.appending(path: "lock")
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            if let lock = try ModeRuntimeLock.tryAcquire(url) { return lock }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        throw ModeRuntimeError.busy
    }

    public func latestRuns() throws -> [ManagedRun] {
        let keys = directory.appending(path: "scripts")
        let paths: [URL]
        do { paths = try FileManager.default.contentsOfDirectory(at: keys, includingPropertiesForKeys: nil) }
        catch where isMissing(error) { return [] }
        return try paths.compactMap { try readJSON(ManagedRun.self, at: $0.appending(path: "current.json")) }
            .sorted { ($0.key.projectID, $0.key.modeID, $0.key.scriptID) < ($1.key.projectID, $1.key.modeID, $1.key.scriptID) }
    }

    public func state(of run: ManagedRun) throws -> ManagedRunState {
        let location = runDirectory(run)
        let saved = try readJSON(ManagedRunState.self, at: location.appending(path: "status.json"))
        if let saved, !saved.status.isActive { return saved }
        let lease = try ModeRuntimeLock.tryAcquire(location.appending(path: "lease"), create: false)
        if let lease {
            defer { lease.unlock() }
            // Re-read after the lease is released so a worker's final write wins.
            if let final = try readJSON(ManagedRunState.self, at: location.appending(path: "status.json")) {
                if !final.status.isActive { return final }
                if let identity = final.identity, identity.isAlive {
                    return ManagedRunState(.running(pid: identity.pid), identity: identity)
                }
            }
            return ManagedRunState(.unobservedExit)
        }
        if let saved {
            if case .running = saved.status, saved.identity?.isAlive != true { return ManagedRunState(.stopping) }
            return saved
        }
        return ManagedRunState(.starting)
    }

    public func isPinned(_ run: ManagedRun) -> Bool {
        FileManager.default.fileExists(atPath: runDirectory(run).appending(path: "pin").path)
    }

    public func setPinned(_ pinned: Bool, run: ManagedRun) throws {
        let path = runDirectory(run).appending(path: "pin")
        if pinned { try Data().write(to: path, options: .atomic) }
        else { try removeIfPresent(path) }
    }

    /// Requires the configuration lock. The caller must resolve discovered processes before starting.
    public func start(key: ModeScriptKey, script: RunnerScript, policy: DeactivationPolicy) async throws -> ManagedRun {
        let pointer = try keyDirectory(key).appending(path: "current.json")
        let previous = try readJSON(ManagedRun.self, at: pointer)
        if let previous, try state(of: previous).status.isActive { return previous }

        let run = ManagedRun(id: UUID(), key: key, script: script, policy: policy, createdAt: Date())
        let location = runDirectory(run)
        try makePrivateDirectory(location)
        try makePrivateDirectory(pointer.deletingLastPathComponent())
        try writeJSON(run, at: location.appending(path: "run.json"))
        guard let lease = try ModeRuntimeLock.tryAcquire(location.appending(path: "lease")) else {
            throw ModeRuntimeError.busy
        }
        do {
            if let previous, isPinned(previous) { try setPinned(true, run: run) }
            try writeJSON(run, at: pointer)
            try spawnWorker(at: location, lease: lease.descriptor)
        } catch {
            if let previous { try writeJSON(previous, at: pointer) }
            else { try removeIfPresent(pointer) }
            try? removeIfPresent(location)
            throw error
        }
        // Closing the parent's descriptor keeps the child's copy of the lease locked.
        lease.closeDescriptor()
        // The previous run is terminal, so its worker has finished writing output.
        if let previous { try? removeIfPresent(runDirectory(previous)) }

        let deadline = ContinuousClock.now + .seconds(5)
        while try state(of: run).status == .starting, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        return run
    }

    /// Requires the configuration lock. Requests are handled by the process's original supervisor.
    public func stop(_ run: ManagedRun, policy: DeactivationPolicy? = nil) async throws {
        let initial = try state(of: run)
        guard initial.status.isActive else { return }
        let location = runDirectory(run)
        let policy = (policy ?? run.policy).effectiveForStop
        let request = location.appending(path: "stop.json")
        if let lease = try ModeRuntimeLock.tryAcquire(location.appending(path: "lease"), create: false) {
            // Recover a foreground process left by an interrupted worker.
            defer { lease.unlock() }
            if let identity = initial.identity {
                try await stopDiscovered(identity, policy: policy, title: run.script.title)
            }
            return
        }
        try writeJSON(policy, at: request)
        let deadline = ContinuousClock.now + .seconds(policy.timeout.seconds + 2)
        repeat {
            if !FileManager.default.fileExists(atPath: request.path), try !state(of: run).status.isActive { return }
            if let lease = try ModeRuntimeLock.tryAcquire(location.appending(path: "lease"), create: false) {
                defer { lease.unlock() }
                if let identity = initial.identity, identity.isAlive {
                    try await stopDiscovered(identity, policy: policy, title: run.script.title)
                }
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        throw ModeRuntimeError.stopping("Process '\(run.script.title)' is still stopping")
    }

    public func output(of run: ManagedRun, since offset: Int64 = 0) throws -> (data: Data, offset: Int64) {
        try ModeRunOutput.read(from: runDirectory(run), since: offset)
    }

    private func keyDirectory(_ key: ModeScriptKey) throws -> URL {
        let data = try JSONEncoder().encode([key.projectID, key.modeID, key.scriptID])
        return directory.appending(path: "scripts").appending(path: Self.digest(data))
    }

    private func runDirectory(_ run: ManagedRun) -> URL {
        directory.appending(path: "runs").appending(path: run.id.uuidString)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func spawnWorker(at location: URL, lease: Int32) throws {
        var actions: posix_spawn_file_actions_t?
        try checkSystem(posix_spawn_file_actions_init(&actions), "Initialize process actions")
        defer { posix_spawn_file_actions_destroy(&actions) }
        // Use a file descriptor above stdio and ensure it survives exec even if
        // the lock's descriptor has the same number.
        try checkSystem(posix_spawn_file_actions_adddup2(&actions, lease, 3), "Inherit worker lease")
        try checkSystem(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0), "Redirect stdin")
        for descriptor in [STDOUT_FILENO, STDERR_FILENO] {
            try checkSystem(posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", O_WRONLY, 0), "Redirect output")
        }
        var attributes: posix_spawnattr_t?
        try checkSystem(posix_spawnattr_init(&attributes), "Initialize worker attributes")
        defer { posix_spawnattr_destroy(&attributes) }
        try checkSystem(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)), "Set worker flags")
        try checkSystem(posix_spawnattr_setpgroup(&attributes, 0), "Set worker process group")
        var pid: pid_t = 0
        let arguments = [executable.path, "--mode-runner-worker", location.path]
        let result = withCStringArray(arguments) { argv in
            withCStringArray(ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }) { envp in
                posix_spawn(&pid, executable.path, &actions, &attributes, argv, envp)
            }
        }
        try checkSystem(result, "Start Mode Runner worker")
        let workerPID = pid
        DispatchQueue.global(qos: .utility).async {
            while waitpid(workerPID, nil, 0) < 0 && errno == EINTR {}
        }
    }
}

public final class ModeRuntimeLock: @unchecked Sendable {
    private let guardLock = NSLock()
    private var fd: Int32

    fileprivate var descriptor: Int32 { guardLock.withLock { fd } }

    private init(_ descriptor: Int32) { fd = descriptor }

    fileprivate static func tryAcquire(_ url: URL, create: Bool = true) throws -> ModeRuntimeLock? {
        let flags = O_RDWR | O_CLOEXEC | O_NOFOLLOW | (create ? O_CREAT : 0)
        let fd = open(url.path, flags, S_IRUSR | S_IWUSR)
        if fd < 0 {
            if !create && errno == ENOENT { return ModeRuntimeLock(-1) }
            throw ModeRuntimeError.system("Open \(url.path)", errno)
        }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return ModeRuntimeLock(fd) }
        let code = errno
        close(fd)
        if code == EWOULDBLOCK { return nil }
        throw ModeRuntimeError.system("Lock \(url.path)", code)
    }

    public func unlock() {
        guardLock.withLock {
            if fd >= 0 { flock(fd, LOCK_UN); close(fd); fd = -1 }
        }
    }

    fileprivate func closeDescriptor() {
        guardLock.withLock {
            if fd >= 0 { close(fd); fd = -1 }
        }
    }

    deinit { closeDescriptor() }
}

extension DeactivationPolicy {
    public var effectiveForStop: DeactivationPolicy {
        let grace = timeout.seconds.isFinite ? min(86_400, max(0, timeout.seconds)) : 2
        if sigint || sigkill { return .init(sigint: sigint, sigkill: sigkill, timeout: .seconds(sigint ? grace : 0)) }
        return .init(sigint: true, sigkill: true, timeout: .seconds(2))
    }
}

public func stopDiscovered(_ identity: ProcessIdentity, policy: DeactivationPolicy, title: String) async throws {
    guard identity.isAlive else { return }
    let supervisor = ProcessSupervisor { _ in }
    guard let process = DiscoveredProcess.snapshot().first(where: { $0.identity == identity }),
          await supervisor.adopt(runID: "external", process: process) else {
        if !identity.isAlive { return }
        throw ModeRuntimeError.conflict("Could not verify process '\(title)'")
    }
    await supervisor.stop(runID: "external", policy: policy.effectiveForStop)
    let deadline = ContinuousClock.now + .seconds(2)
    while identity.isAlive, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
    if identity.isAlive { throw ModeRuntimeError.stopping("Process '\(title)' is still stopping") }
}

func makePrivateDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
}

func readJSON<T: Decodable>(_ type: T.Type, at url: URL) throws -> T? {
    do { return try JSONDecoder().decode(type, from: Data(contentsOf: url)) }
    catch where isMissing(error) { return nil }
}

func writeJSON<T: Encodable>(_ value: T, at url: URL) throws {
    try JSONEncoder().encode(value).write(to: url, options: .atomic)
}

func removeIfPresent(_ url: URL) throws {
    do { try FileManager.default.removeItem(at: url) }
    catch where isMissing(error) {}
}

func isMissing(_ error: Error) -> Bool {
    let cocoa = error as NSError
    return cocoa.domain == NSCocoaErrorDomain &&
        [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(cocoa.code)
}

private func checkSystem(_ code: Int32, _ operation: String) throws {
    if code != 0 { throw ModeRuntimeError.system(operation, code) }
}
