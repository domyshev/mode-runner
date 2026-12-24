import Foundation
import ModeRunnerCore
import Testing
@testable import ModeRunnerApp

@MainActor
@Test func cliAndGUIControlTheSameModeAndLogs() async throws {
    let executable = try #require(ProcessInfo.processInfo.environment["MODE_RUNNER_TEST_CLI"])
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let config = directory.appending(path: "config.yaml")
    try """
    tabs:
      - id: example
        title: Example
        buttons:
          - id: server
            title: Server
            scripts: [{id: work, title: Work, command: 'echo shared-output; exec sleep 60'}]
    """.write(to: config, atomically: true, encoding: .utf8)

    let variant = directory.appending(path: "config.variant.yaml")
    try FileManager.default.copyItem(at: config, to: variant)
    let state = AppState(requireStopConfirmation: false, configURL: config)
    defer { Task { await state.shutdown() } }
    let tab = try #require(state.selectedTab)
    let mode = try #require(tab.buttons.first)
    // An AppState start and a separate CLI start can race for a script without a cwd.
    // Discovery alone cannot identify that process.
    state.startMode(mode, in: tab)
    let first = try await interopCLI(executable, config: config, ["start", "example", "server", "--wait", "--json"])
    let firstPID = try #require(first.processes.compactMap(\.pid).first)
    try await waitForSharedState {
        state.busyTabs.isEmpty && state.runs.count == 1 &&
            state.logs.values.contains { $0.status == .running(pid: firstPID) && $0.buffer.string.contains("shared-output") }
    }

    let second = try await interopCLI(executable, config: config, ["restart", "example", "server", "--wait", "--json"])
    let secondPID = try #require(second.processes.compactMap(\.pid).first)
    #expect(firstPID != secondPID)
    try await waitForSharedState { state.logs.values.contains { $0.status == .running(pid: secondPID) } }

    try await state.preserveProcesses(executablePath: executable)
    let reopened = AppState(requireStopConfirmation: false, configURL: config)
    defer { Task { await reopened.shutdown() } }
    try await waitForSharedState {
        reopened.logs.values.contains { $0.status == .running(pid: secondPID) && $0.buffer.string.contains("shared-output") }
    }
    reopened.selectConfiguration(variant)
    #expect(reopened.visibleScripts.isEmpty)
    #expect(reopened.runningMode(in: tab) == nil)
    reopened.selectConfiguration(config)
    #expect(reopened.runningMode(in: tab)?.id == mode.id)
    reopened.stopMode(mode, in: tab)
    try await waitForSharedState { reopened.busyTabs.isEmpty && reopened.runningMode(in: tab) == nil }
    let stopped = try await interopCLI(executable, config: config, ["status", "example", "--json"])
    #expect(stopped.processes.compactMap(\.pid).isEmpty)
    await reopened.shutdown()
    await state.shutdown()
}

private struct InteropStatus: Decodable {
    struct Entry: Decodable { let pid: Int32? }
    let processes: [Entry]
}

private func interopCLI(_ executable: String, config: URL, _ arguments: [String]) async throws -> InteropStatus {
    try await Task.detached {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["--config", config.path] + arguments
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return try JSONDecoder().decode(InteropStatus.self, from: data)
    }.value
}

@MainActor
private func waitForSharedState(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
    try #require(condition())
}
