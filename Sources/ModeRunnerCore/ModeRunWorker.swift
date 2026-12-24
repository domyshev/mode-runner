import Darwin
import Foundation

public enum ModeRunWorker {
    public static func run(at directory: URL) async {
        // Keep the worker lease until process exit and prevent the script from inheriting it.
        guard fcntl(3, F_SETFD, FD_CLOEXEC) == 0 else { return }
        let statusURL = directory.appending(path: "status.json")
        let requestURL = directory.appending(path: "stop.json")
        do {
            guard let run = try readJSON(ManagedRun.self, at: directory.appending(path: "run.json")) else { return }
            let events = AsyncStream<ProcessEvent>.makeStream()
            let output = ModeRunOutput(directory: directory)
            let supervisor = ProcessSupervisor { event in
                switch event {
                case let .output(_, stream, data): output.append(data, stream: stream)
                case .status: events.continuation.yield(event)
                }
            }
            let pid = try await supervisor.start(runID: run.id.uuidString, spec: run.script.launchSpec())
            let identity = ProcessIdentity.read(pid: pid)
            let initial = ManagedRunState(.running(pid: pid), identity: identity)
            do { try writeJSON(initial, at: statusURL) }
            catch {
                await supervisor.stop(runID: run.id.uuidString, policy: .init(sigkill: true))
                throw error
            }
            let requests = Task {
                while !Task.isCancelled {
                    if let policy = try? readJSON(DeactivationPolicy.self, at: requestURL) {
                        try? writeJSON(ManagedRunState(.stopping, identity: identity), at: statusURL)
                        await Task.detached {
                            await supervisor.stop(runID: run.id.uuidString, policy: policy)
                        }.value
                        try? removeIfPresent(requestURL)
                        if Task.isCancelled { return }
                        try? writeJSON(initial, at: statusURL)
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
            for await event in events.stream {
                guard case let .status(_, status) = event, !status.isActive else { continue }
                requests.cancel()
                await requests.value
                try writeJSON(ManagedRunState(status), at: statusURL)
                return
            }
        } catch {
            try? writeJSON(ManagedRunState(.failed(message: error.localizedDescription)), at: statusURL)
        }
    }
}

final class ModeRunOutput: @unchecked Sendable {
    private let lock = NSLock()
    private static let chunkSize = 2_500_000
    private let directory: URL
    private var offset: Int64 = 0
    private var handle: FileHandle?

    init(directory: URL) { self.directory = directory }

    func append(_ data: Data, stream: OutputStream) {
        lock.withLock {
            if stream == .stderr { try? write(Data("[stderr] ".utf8)) }
            try? write(data)
        }
    }

    private func write(_ data: Data) throws {
        var remaining = data[...]
        while !remaining.isEmpty {
            let chunkSize = Int64(Self.chunkSize)
            let chunk = offset / chunkSize
            let position = Int(offset % chunkSize)
            if position == 0 {
                let path = Self.chunkURL(chunk, in: directory)
                try Data().write(to: path)
                handle = try FileHandle(forWritingTo: path)
                if chunk >= 2 { try? removeIfPresent(Self.chunkURL(chunk - 2, in: directory)) }
            }
            let count = min(remaining.count, Self.chunkSize - position)
            try handle?.write(contentsOf: remaining.prefix(count))
            offset += Int64(count)
            remaining = remaining.dropFirst(count)
        }
    }

    static func read(from directory: URL, since offset: Int64) throws -> (data: Data, offset: Int64) {
        let paths: [URL]
        do { paths = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
        catch where isMissing(error) { return (Data(), offset) }
        let chunks = paths.filter { $0.pathExtension == "log" }
            .compactMap { Int64($0.deletingPathExtension().lastPathComponent) }.sorted()
        var data = Data()
        var end = offset
        for chunk in chunks.suffix(2) {
            let start = chunk * Int64(chunkSize)
            guard start + Int64(chunkSize) > offset else { continue }
            let file: FileHandle
            do { file = try FileHandle(forReadingFrom: chunkURL(chunk, in: directory)) }
            catch where isMissing(error) { continue }
            defer { try? file.close() }
            let position = max(0, offset - start)
            try file.seek(toOffset: UInt64(position))
            let bytes = try file.read(upToCount: chunkSize - Int(position)) ?? Data()
            if !bytes.isEmpty {
                data.append(bytes)
                end = start + position + Int64(bytes.count)
            }
        }
        return (data, end)
    }

    private static func chunkURL(_ chunk: Int64, in directory: URL) -> URL {
        directory.appending(path: "\(chunk).log")
    }
}
