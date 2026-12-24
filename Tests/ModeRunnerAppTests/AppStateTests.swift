import AppKit
import Combine
import Foundation
import Testing
import ModeRunnerCore
@testable import ModeRunnerApp

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<200 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw NSError(domain: "AppStateTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for state"])
}

@MainActor
@Test func runningButtonTurnsGreenAndClearsAfterStop() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try "".write(to: dir.appending(path: ".zshrc"), atomically: true, encoding: .utf8)
    let yaml = """
    tabs:
      - id: test
        title: Test
        buttons:
          - id: server
            title: Server
            on_deactivate:
              sigkill: true
            scripts:
              - id: server
                title: Server
                executable: /bin/sleep
                arguments: [30]
          - id: scripts
            title: Scripts
            environment:
              ZDOTDIR: \(dir.path)
            runner: [/bin/echo]
            source:
              type: package_scripts
    """
    let config = dir.appending(path: "config.yaml")
    try yaml.write(to: config, atomically: true, encoding: .utf8)
    try #"{"scripts":{"build":"echo build"}}"#.write(to: dir.appending(path: "package.json"), atomically: true, encoding: .utf8)
    let state = AppState(requireStopConfirmation: false, configURL: config)
    defer { Task { await state.shutdown() } }
    let tab = try #require(state.selectedTab)
    let server = tab.buttons[0]
    state.toggle(server, in: tab)
    try await waitUntil { state.activity(server, in: tab) == .running }
    let firstID = try #require(state.runs.first?.id)
    state.launch(MenuItem(id: "build", title: "build", arguments: ["build"]), button: tab.buttons[1], tab: tab)
    try await waitUntil { state.runs.count == 2 && state.logs[state.runs[1].id]?.status == .exited(code: 0) }
    #expect(state.activity(server, in: tab) == .running)
    #expect(state.visibleScripts.count == 2)
    state.reload()
    #expect(state.visibleScripts.count == 2)
    #expect(state.activity(server, in: tab) == .running)
    await state.stop(firstID)
    try await waitUntil { state.logs[firstID]?.status?.isRunning == false }
    #expect(state.activity(server, in: tab) == .idle)
    #expect(state.activeModes[tab.id] == nil)
    let retainedLog = state.logs[firstID]?.buffer.string
    #expect(!state.canClose(firstID))
    state.close(firstID)
    #expect(state.runs.count == 2)
    #expect(state.visibleScripts.contains { $0.id == firstID })
    #expect(state.logs[firstID]?.buffer.string == retainedLog)
    let menuID = try #require(state.runs.first { $0.isMenu }?.id)
    #expect(state.canClose(menuID))
    state.close(menuID)
    #expect(state.runs.count == 1)
    #expect(state.runs.first?.id == firstID)
    await state.shutdown()
}

@MainActor
@Test func modeTransitionMovesLoaderAndLocksButtonsUntilCompletion() async throws {
    let config = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: config) }
    try """
    tabs:
      - id: test
        title: Test
        buttons:
          - id: primary
            title: Primary
            on_deactivate: {sigint: true, sigkill: true, timeout: 0.2s}
            scripts:
              - {id: server, title: Server, executable: /bin/sleep, arguments: [30]}
          - id: secondary
            title: Secondary
            on_deactivate: {sigkill: true}
            scripts:
              - {id: server, title: Server, executable: /bin/sleep, arguments: [30]}
    """.write(to: config, atomically: true, encoding: .utf8)
    let state = AppState(requireStopConfirmation: false, configURL: config)
    defer { Task { await state.shutdown() } }
    let tab = try #require(state.selectedTab)
    let primary = tab.buttons[0]
    let secondary = tab.buttons[1]
    state.toggle(primary, in: tab)
    #expect(state.activity(primary, in: tab) == .transitioning)
    #expect(state.busyTabs.contains(tab.id))
    try await waitUntil { state.activity(primary, in: tab) == .running && state.busyTabs.isEmpty }

    var phases: [Set<String>] = []
    var phasesWereBusy = true
    let subscription = state.$transitioningModes.dropFirst().sink { modes in
        if let phase = modes[tab.id] {
            phases.append(phase)
            phasesWereBusy = phasesWereBusy && state.busyTabs.contains(tab.id)
        }
    }
    defer { subscription.cancel() }
    state.toggle(secondary, in: tab)
    #expect(state.activity(primary, in: tab) == .transitioning)
    #expect(state.activity(secondary, in: tab) == .idle)
    #expect(state.busyTabs.contains(tab.id))
    state.toggle(primary, in: tab)
    state.toggle(secondary, in: tab)
    try await waitUntil { state.activity(secondary, in: tab) == .running && state.busyTabs.isEmpty }
    #expect(phases == [[primary.id], [secondary.id]])
    #expect(phasesWereBusy)
    #expect(state.transitioningModes.isEmpty)
    #expect(state.activity(primary, in: tab) == .idle)
    #expect(state.runs.count == 2)

    state.toggle(secondary, in: tab)
    #expect(state.activity(secondary, in: tab) == .transitioning)
    #expect(state.busyTabs.contains(tab.id))
    try await waitUntil { state.activity(secondary, in: tab) == .idle && state.busyTabs.isEmpty }
    #expect(state.transitioningModes.isEmpty)
    #expect(state.logs.values.allSatisfy { $0.status?.isRunning == false })
    await state.shutdown()
}

@MainActor
@Test func modeSelectionSurvivesStopAndRestartReplacesAllProcesses() async throws {
    let config = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: config) }
    try """
    tabs:
      - id: test
        title: Test
        buttons:
          - id: primary
            title: Primary
            on_deactivate: {sigkill: true}
            scripts:
              - {id: one, title: One, executable: /bin/sleep, arguments: [30]}
              - {id: two, title: Two, executable: /bin/sleep, arguments: [30]}
          - id: secondary
            title: Secondary
            on_deactivate: {sigkill: true}
            scripts:
              - {id: one, title: One, executable: /bin/sleep, arguments: [30]}
    """.write(to: config, atomically: true, encoding: .utf8)
    let state = AppState(requireStopConfirmation: false, configURL: config)
    defer { Task { await state.shutdown() } }
    let tab = try #require(state.selectedTab)
    let primary = tab.buttons[0]
    let secondary = tab.buttons[1]
    #expect(state.selectedMode(in: tab)?.id == primary.id)
    state.startMode(primary, in: tab)
    try await waitUntil { state.activity(primary, in: tab) == .running && state.busyTabs.isEmpty }
    let original = state.runs.map(\.id)
    state.startMode(primary, in: tab)
    #expect(state.runs.count == 2)
    state.restartMode(primary, in: tab)
    try await waitUntil { state.runs.count == 4 && state.activity(primary, in: tab) == .running && state.busyTabs.isEmpty }
    #expect(original.allSatisfy { state.logs[$0]?.status?.isRunning == false })
    state.startMode(secondary, in: tab)
    try await waitUntil { state.runningMode(in: tab)?.id == secondary.id && state.busyTabs.isEmpty }
    #expect(state.selectedMode(in: tab)?.id == secondary.id)
    #expect(state.runs.filter { state.logs[$0.id]?.status?.isRunning == true }.count == 1)
    state.stopMode(secondary, in: tab)
    try await waitUntil { state.runningMode(in: tab) == nil && state.busyTabs.isEmpty }
    #expect(state.selectedMode(in: tab)?.id == secondary.id)
    state.startMode(secondary, in: tab)
    try await waitUntil { state.runningMode(in: tab)?.id == secondary.id && state.busyTabs.isEmpty }
    await state.shutdown()
}

@MainActor
@Test func failedModeIsRedAndCanBeRestarted() async throws {
    let config = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: config) }
    let yaml = """
    tabs:
      - id: test
        title: Test
        buttons:
          - id: fail
            title: Fail
            scripts:
              - id: fail
                title: Fail
                executable: /bin/sh
                arguments: [-c, 'exit 7']
    """
    try yaml.write(to: config, atomically: true, encoding: .utf8)
    let state = AppState(requireStopConfirmation: false, configURL: config)
    defer { Task { await state.shutdown() } }
    let tab = try #require(state.selectedTab)
    let button = tab.buttons[0]
    state.toggle(button, in: tab)
    try await waitUntil { state.activity(button, in: tab) == .failed && !state.busyTabs.contains(tab.id) }
    #expect(state.transitioningModes.isEmpty)
    state.toggle(button, in: tab)
    try await waitUntil { state.runs.count == 2 && state.logs[state.runs[1].id]?.status == .exited(code: 7) }
    #expect(state.runs[0].id != state.runs[1].id)
    #expect(state.visibleScripts.count == 1)
    #expect(state.visibleScripts.first?.id == state.runs.last?.id)
    await state.shutdown()
}

@MainActor
@Test func seedRunsAreSerializedAndCompletedHistoryIsBounded() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try "".write(to: dir.appending(path: ".zshrc"), atomically: true, encoding: .utf8)
    try "[]".write(to: dir.appending(path: "seeds.json"), atomically: true, encoding: .utf8)
    let yaml = """
    tabs:
      - id: test
        title: Test
        buttons:
          - id: seeds
            title: Seeds
            runner: [/bin/sleep]
            environment:
              ZDOTDIR: \(dir.path)
            source: {type: json_file, path: seeds.json}
            on_deactivate: {sigkill: true}
    """
    let config = dir.appending(path: "config.yaml")
    try yaml.write(to: config, atomically: true, encoding: .utf8)
    let state = AppState(requireStopConfirmation: false, configURL: config)
    defer { Task { await state.shutdown() } }
    let tab = try #require(state.selectedTab)
    let button = tab.buttons[0]
    let slow = MenuItem(id: "slow", title: "Slow", arguments: ["30"])
    state.launch(slow, button: button, tab: tab)
    state.launch(slow, button: button, tab: tab)
    #expect(state.runs.count == 1)
    try await waitUntil { state.activity(button, in: tab) == .running }
    let id = try #require(state.selectedOutputID)
    state.close(id)
    #expect(state.runs.count == 1)
    await state.stop(id)
    try await waitUntil { !state.seedIsRunning(button) }
    #expect(state.canClose(id))
    state.close(id)
    #expect(state.runs.isEmpty)
    #expect(state.logs[id] == nil)
    let fast = MenuItem(id: "fast", title: "Fast", arguments: ["0"])
    for _ in 0..<23 {
        state.launch(fast, button: button, tab: tab)
        try await waitUntil { !state.seedIsRunning(button) }
    }
    #expect(state.runs.count <= 21)
    #expect(state.logs.count == state.runs.count)
    await state.shutdown()
}

@MainActor
@Test func groupFailureIsNotHiddenByAnotherSuccessfulCommand() async throws {
    let config = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: config) }
    let yaml = """
    tabs:
      - id: group
        title: Group
        buttons:
          - id: pair
            title: Pair
            scripts:
              - id: fail
                title: Fail
                executable: /bin/sh
                arguments: [-c, 'exit 7']
              - id: success
                title: Success
                executable: /bin/sleep
                arguments: [0]
    """
    try yaml.write(to: config, atomically: true, encoding: .utf8)
    let state = AppState(requireStopConfirmation: false, configURL: config)
    defer { Task { await state.shutdown() } }
    let tab = try #require(state.selectedTab)
    let button = tab.buttons[0]
    state.toggle(button, in: tab)
    try await waitUntil {
        state.runs.count == 2 && state.busyTabs.isEmpty &&
            state.logs.values.allSatisfy { $0.status?.isRunning == false }
    }
    #expect(state.activity(button, in: tab) == .failed)
    await state.shutdown()
}

@MainActor
@Test func switchingModesScopesLogsAndRestartShowsOnlyLatestConfiguredScripts() async throws {
    let config = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: config) }
    try """
    tabs:
      - id: test
        title: Test
        buttons:
          - id: lab
            title: Lab
            on_deactivate: {sigkill: true}
            scripts:
              - {id: dev, title: Dev, executable: /bin/sleep, arguments: [30]}
          - id: mock
            title: Mock
            on_deactivate: {sigkill: true}
            scripts:
              - {id: dev, title: Dev, executable: /bin/sleep, arguments: [30]}
              - {id: backend, title: Backend, executable: /bin/sleep, arguments: [30]}
    """.write(to: config, atomically: true, encoding: .utf8)
    let state = AppState(requireStopConfirmation: false, configURL: config)
    defer { Task { await state.shutdown() } }
    let tab = try #require(state.selectedTab)
    state.toggle(tab.buttons[0], in: tab)
    try await waitUntil { state.activity(tab.buttons[0], in: tab) == .running && state.busyTabs.isEmpty }
    let firstLabID = try #require(state.selectedOutputID)
    state.toggle(tab.buttons[1], in: tab)
    try await waitUntil { state.activity(tab.buttons[1], in: tab) == .running && state.busyTabs.isEmpty }
    #expect(state.visibleScripts.count == 2)
    #expect(state.visibleScripts.allSatisfy { $0.buttonID == "mock" })
    #expect(state.selectedOutputID == state.visibleScripts.first?.id)
    #expect(state.selectedRun?.script.id == "dev")
    state.toggle(tab.buttons[0], in: tab)
    try await waitUntil { state.activity(tab.buttons[0], in: tab) == .running && state.busyTabs.isEmpty }
    #expect(state.visibleScripts.count == 1)
    #expect(state.visibleScripts.first?.buttonID == "lab")
    #expect(state.visibleScripts.first?.id != firstLabID)
    state.toggle(tab.buttons[0], in: tab)
    try await waitUntil { state.activity(tab.buttons[0], in: tab) == .idle && state.busyTabs.isEmpty }
    #expect(state.visibleScripts.count == 1)
    state.reload()
    #expect(state.visibleScripts.count == 1)
    await state.shutdown()
}

@MainActor
@Test func reloadSelectedRestartsOnlySelectedProcessAndRejectsRepeatedClicks() async throws {
    let config = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: config) }
    try """
    tabs:
      - id: test
        title: Test
        buttons:
          - id: pair
            title: Pair
            on_deactivate: {sigkill: true}
            scripts:
              - {id: frontend, title: Frontend, executable: /bin/sh, arguments: [-c, 'echo ready; exec sleep 30']}
              - {id: backend, title: Backend, executable: /bin/sleep, arguments: [30]}
    """.write(to: config, atomically: true, encoding: .utf8)
    let state = AppState(requireStopConfirmation: false, configURL: config)
    defer { Task { await state.shutdown() } }
    let tab = try #require(state.selectedTab)
    let button = tab.buttons[0]
    state.toggle(button, in: tab)
    try await waitUntil { state.activity(button, in: tab) == .running && state.busyTabs.isEmpty }
    let frontend = try #require(state.runs.first)
    let backend = try #require(state.runs.last)
    let frontendStatus = state.logs[frontend.id]?.status
    let backendStatus = state.logs[backend.id]?.status
    state.selectedOutputID = frontend.id
    state.reloadSelected()
    state.reloadSelected()
    try await waitUntil {
        state.restartingRuns.isEmpty && state.logs[frontend.id]?.status != frontendStatus &&
        state.activity(button, in: tab) == .running && state.logs[frontend.id]?.buffer.string == "ready\n"
    }
    #expect(state.runs.count == 2)
    #expect(state.visibleScripts.count == 2)
    #expect(state.logs[backend.id]?.status == backendStatus)
    #expect(state.selectedOutputID == frontend.id)
    #expect(state.activeModes[tab.id] == button.id)
    #expect(state.runs.first?.requestedStop == false)
    await state.shutdown()
}

@MainActor
@Test func startSelectedResumesOnlyStoppedProcessAndRejectsRepeatedClicks() async throws {
    let config = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: config) }
    try """
    tabs:
      - id: test
        title: Test
        buttons:
          - id: pair
            title: Pair
            on_deactivate: {sigkill: true}
            scripts:
              - {id: frontend, title: Frontend, executable: /bin/sh, arguments: [-c, 'echo ready; exec sleep 30']}
              - {id: backend, title: Backend, executable: /bin/sleep, arguments: [30]}
          - id: other
            title: Other
            on_deactivate: {sigkill: true}
            scripts:
              - {id: server, title: Server, executable: /bin/sleep, arguments: [30]}
    """.write(to: config, atomically: true, encoding: .utf8)
    let state = AppState(requireStopConfirmation: false, configURL: config)
    defer { Task { await state.shutdown() } }
    let tab = try #require(state.selectedTab)
    let button = tab.buttons[0]
    state.startMode(button, in: tab)
    try await waitUntil { state.activity(button, in: tab) == .running && state.busyTabs.isEmpty }
    let frontend = try #require(state.runs.first)
    let backend = try #require(state.runs.last)
    let backendStatus = state.logs[backend.id]?.status
    state.selectedOutputID = frontend.id
    #expect(!state.canStartSelected)
    state.stopSelected()
    try await waitUntil { state.busyTabs.isEmpty && state.logs[frontend.id]?.status?.isRunning == false }
    #expect(state.canStartSelected)
    state.startSelected()
    state.startSelected()
    #expect(state.startingRuns == [frontend.id])
    #expect(!state.canStartSelected)
    state.close(frontend.id)
    try await waitUntil {
        state.startingRuns.isEmpty && state.logs[frontend.id]?.status?.isRunning == true &&
        state.logs[frontend.id]?.buffer.string == "ready\n"
    }
    #expect(state.runs.count == 2)
    #expect(state.visibleScripts.count == 2)
    #expect(state.logs[backend.id]?.status == backendStatus)
    #expect(state.selectedOutputID == frontend.id)
    #expect(state.runs.first?.requestedStop == false)
    #expect(state.activeModes[tab.id] == button.id)

    state.stopMode(button, in: tab)
    try await waitUntil { state.busyTabs.isEmpty && state.runningMode(in: tab) == nil }
    #expect(state.canStartSelected)
    state.startSelected()
    try await waitUntil { state.busyTabs.isEmpty && state.runningMode(in: tab)?.id == button.id }
    #expect(state.logs[backend.id]?.status?.isRunning == false)
    #expect(state.activeModes[tab.id] == button.id)

    state.startMode(tab.buttons[1], in: tab)
    try await waitUntil { state.busyTabs.isEmpty && state.runningMode(in: tab)?.id == "other" }
    state.selectMode(button, in: tab)
    state.selectedOutputID = frontend.id
    #expect(state.canStartSelected)
    state.startSelected()
    try await waitUntil { state.busyTabs.isEmpty && state.logs[frontend.id]?.status?.isRunning == true }
    #expect(state.logs[backend.id]?.status?.isRunning == false)
    #expect(state.runs.filter { $0.buttonID == "other" }.allSatisfy { state.logs[$0.id]?.status?.isRunning == false })
    await state.shutdown()
}

@MainActor
@Test func reloadSelectedPreservesMenuCommandAndContext() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try "".write(to: dir.appending(path: ".zshrc"), atomically: true, encoding: .utf8)
    try "[]".write(to: dir.appending(path: "seeds.json"), atomically: true, encoding: .utf8)
    let config = dir.appending(path: "config.yaml")
    try """
    tabs:
      - id: test
        title: Test
        buttons:
          - id: seeds
            title: Seeds
            runner: [/bin/sleep]
            environment:
              ZDOTDIR: \(dir.path)
            source: {type: json_file, path: seeds.json}
            on_deactivate: {sigkill: true}
    """.write(to: config, atomically: true, encoding: .utf8)
    let state = AppState(requireStopConfirmation: false, configURL: config)
    defer { Task { await state.shutdown() } }
    let tab = try #require(state.selectedTab)
    let button = tab.buttons[0]
    state.launch(MenuItem(id: "slow", title: "Slow", arguments: ["30"]), button: button, tab: tab)
    try await waitUntil { state.activity(button, in: tab) == .running }
    let original = try #require(state.selectedRun)
    let status = state.logs[original.id]?.status
    state.reloadSelected()
    try await waitUntil {
        state.restartingRuns.isEmpty && state.logs[original.id]?.status != status &&
        state.activity(button, in: tab) == .running
    }
    #expect(state.runs.count == 1)
    #expect(state.selectedRun?.script == original.script)
    #expect(state.selectedRun?.contextModeID == original.contextModeID)
    #expect(state.seedIsRunning(button))
    state.stopSelected()
    try await waitUntil { state.busyTabs.isEmpty && !state.seedIsRunning(button) }
    #expect(state.canStartSelected)
    state.startSelected()
    state.startSelected()
    try await waitUntil { state.startingRuns.isEmpty && state.seedIsRunning(button) }
    #expect(state.runs.count == 1)
    #expect(state.selectedRun?.script == original.script)
    #expect(state.selectedRun?.contextModeID == original.contextModeID)
    await state.shutdown()
}

@MainActor
@Test func selectingModeDoesNotStartStopOrRestartProcesses() async throws {
    let config = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: config) }
    try """
    tabs:
      - id: test
        title: Test
        buttons:
          - id: primary
            title: Primary
            on_deactivate: {sigkill: true}
            scripts:
              - {id: server, title: Server, executable: /bin/sleep, arguments: [30]}
          - id: secondary
            title: Secondary
            on_deactivate: {sigkill: true}
            scripts:
              - {id: server, title: Server, executable: /bin/sleep, arguments: [30]}
    """.write(to: config, atomically: true, encoding: .utf8)
    let state = AppState(requireStopConfirmation: false, configURL: config)
    defer { Task { await state.shutdown() } }
    let tab = try #require(state.selectedTab)
    let primary = tab.buttons[0]
    let secondary = tab.buttons[1]
    state.selectMode(secondary, in: tab)
    #expect(state.selectedMode(in: tab)?.id == secondary.id)
    #expect(state.runs.isEmpty)
    #expect(state.busyTabs.isEmpty)
    state.startMode(primary, in: tab)
    try await waitUntil { state.runningMode(in: tab)?.id == primary.id && state.busyTabs.isEmpty }
    let run = try #require(state.runs.first)
    let originalStatus = state.logs[run.id]?.status
    state.selectMode(secondary, in: tab)
    #expect(state.runningMode(in: tab)?.id == primary.id)
    #expect(state.activeModes[tab.id] == primary.id)
    #expect(state.logs[run.id]?.status == originalStatus)
    #expect(state.runs.count == 1)
    #expect(state.visibleScripts.isEmpty)
    #expect(state.selectedOutputID == nil)
    state.selectMode(primary, in: tab)
    #expect(state.selectedOutputID == run.id)
    #expect(state.logs[run.id]?.status == originalStatus)
    state.selectMode(secondary, in: tab)
    state.stopMode(primary, in: tab)
    try await waitUntil { state.runningMode(in: tab) == nil && state.busyTabs.isEmpty }
    #expect(state.selectedMode(in: tab)?.id == secondary.id)
    await state.shutdown()
}

@MainActor
@Test func projectOrderPersistsAcrossRelaunchAndConfigurationChanges() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let config = directory.appending(path: "config.yaml")
    let suite = "ModeRunnerTests/" + UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    func writeTabs(_ ids: [String], to url: URL) throws {
        let tabs = ids.map { "  - {id: \($0), title: \($0), buttons: []}" }.joined(separator: "\n")
        try ("tabs:\n" + tabs).write(to: url, atomically: true, encoding: .utf8)
    }
    try writeTabs(["one", "two", "three"], to: config)
    let state = AppState(requireStopConfirmation: false, configURL: config, preferences: preferences)
    state.selectedTabID = "two"
    #expect(state.moveTab("one", to: "three"))
    #expect(state.configuration?.tabs.map(\.id) == ["two", "three", "one"])
    #expect(state.selectedTabID == "two")
    #expect(!state.moveTab("missing", to: "two"))
    #expect(!state.moveTab("two", to: "two"))
    #expect(state.moveTab("one", to: "two"))
    #expect(state.configuration?.tabs.map(\.id) == ["one", "two", "three"])
    #expect(state.moveTab("three", to: "one"))
    state.reload()
    #expect(state.configuration?.tabs.map(\.id) == ["three", "one", "two"])
    let relaunched = AppState(requireStopConfirmation: false, configURL: config, preferences: preferences)
    #expect(relaunched.configuration?.tabs.map(\.id) == ["three", "one", "two"])
    try writeTabs(["two", "four", "three"], to: config)
    relaunched.reload()
    #expect(relaunched.configuration?.tabs.map(\.id) == ["three", "two", "four"])
    let otherConfig = directory.appending(path: "other.yaml")
    try writeTabs(["two", "three"], to: otherConfig)
    let independent = AppState(requireStopConfirmation: false, configURL: otherConfig, preferences: preferences)
    #expect(independent.configuration?.tabs.map(\.id) == ["two", "three"])
}

@MainActor
@Test func projectDragTargetsFollowTabLayoutAndRejectOutsideDrops() {
    let tabs = ["one", "two", "three"].map { RunnerTab(id: $0, title: $0, buttons: []) }
    #expect(projectTabID(at: CGPoint(x: 0, y: 12), width: 656, tabs: tabs) == "one")
    #expect(projectTabID(at: CGPoint(x: 219, y: 12), width: 656, tabs: tabs) == "one")
    #expect(projectTabID(at: CGPoint(x: 220, y: 12), width: 656, tabs: tabs) == "two")
    #expect(projectTabID(at: CGPoint(x: 440, y: 12), width: 656, tabs: tabs) == "three")
    #expect(projectTabID(at: CGPoint(x: 655, y: 24), width: 656, tabs: tabs) == "three")
    #expect(projectTabID(at: CGPoint(x: -1, y: 12), width: 656, tabs: tabs) == nil)
    #expect(projectTabID(at: CGPoint(x: 656, y: 12), width: 656, tabs: tabs) == nil)
    #expect(projectTabID(at: CGPoint(x: 100, y: 25), width: 656, tabs: tabs) == nil)
    #expect(projectTabID(at: CGPoint(x: 100, y: -1), width: 656, tabs: tabs) == nil)
    #expect(projectTabID(at: .zero, width: 0, tabs: tabs) == nil)
    #expect(projectTabID(at: .zero, width: 656, tabs: []) == nil)
}

@MainActor
@Test func lifecycleLoadersTrackOnlyTheClickedActionAndRejectInactiveModeStop() async throws {
    let config = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: config) }
    try """
    tabs:
      - id: test
        title: Test
        buttons:
          - id: mock
            title: Mock
            on_deactivate: {sigkill: true}
            scripts:
              - {id: server, title: Server, executable: /bin/sleep, arguments: [30]}
          - id: lab
            title: Lab
            on_deactivate: {sigkill: true}
            scripts:
              - {id: server, title: Server, executable: /bin/sleep, arguments: [30]}
    """.write(to: config, atomically: true, encoding: .utf8)
    let state = AppState(requireStopConfirmation: false, configURL: config)
    defer { Task { await state.shutdown() } }
    let tab = try #require(state.selectedTab)
    let mock = tab.buttons[0]
    let lab = tab.buttons[1]
    state.startMode(mock, in: tab)
    #expect(state.modeActions[tab.id] == .start)
    try await waitUntil { state.busyTabs.isEmpty && state.runningMode(in: tab)?.id == mock.id }
    #expect(state.modeActions.isEmpty)
    state.selectMode(lab, in: tab)
    state.stopMode(try #require(state.selectedMode(in: tab)), in: tab)
    #expect(state.modeActions.isEmpty)
    #expect(state.runningMode(in: tab)?.id == mock.id)

    state.selectMode(mock, in: tab)
    state.restartMode(mock, in: tab)
    #expect(state.modeActions[tab.id] == .restart)
    #expect(state.stoppingRuns.isEmpty)
    try await waitUntil { state.busyTabs.isEmpty && state.runningMode(in: tab)?.id == mock.id }
    let id = try #require(state.selectedOutputID)
    state.reloadSelected()
    #expect(state.restartingRuns == [id])
    #expect(state.modeActions.isEmpty)
    #expect(state.stoppingRuns.isEmpty)
    try await waitUntil { state.restartingRuns.isEmpty && state.logs[id]?.status?.isRunning == true }
    state.stopSelected()
    #expect(state.stoppingRuns == [id])
    #expect(state.modeActions.isEmpty)
    #expect(state.restartingRuns.isEmpty)
    state.reloadSelected()
    #expect(state.restartingRuns.isEmpty)
    state.startMode(lab, in: tab)
    #expect(state.modeActions.isEmpty)
    try await waitUntil { state.stoppingRuns.isEmpty && state.logs[id]?.status?.isRunning == false }

    state.startMode(mock, in: tab)
    try await waitUntil { state.busyTabs.isEmpty && state.runningMode(in: tab)?.id == mock.id }
    state.stopMode(mock, in: tab)
    #expect(state.modeActions[tab.id] == .stop)
    try await waitUntil { state.busyTabs.isEmpty && state.runningMode(in: tab) == nil }
    #expect(state.modeActions.isEmpty)
    await state.shutdown()
}


@MainActor
@Test func selectorLoadsOnlySelectedConfigurationAndHandlesRemoval() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let suite = "selector-tests-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let base = directory.appending(path: "config.yaml")
    let example = directory.appending(path: "config.example.yaml")
    try "tabs: [{id: base, title: Base, buttons: []}]".write(to: base, atomically: true, encoding: .utf8)
    try "tabs: [{id: demo, title: Demo, buttons: []}]".write(to: example, atomically: true, encoding: .utf8)
    let state = AppState(requireStopConfirmation: false, configURL: base, preferences: preferences)
    #expect(state.configurationFiles == [base, example])
    state.selectConfiguration(example)
    #expect(state.configURL == example)
    #expect(state.configuration?.tabs.map(\.id) == ["demo"])
    #expect(preferences.string(forKey: "selectedConfiguration/\(directory.path)") == example.path)
    try "tabs: [invalid".write(to: example, atomically: true, encoding: .utf8)
    state.reload()
    #expect(state.configuration == nil)
    #expect(state.errorMessage?.contains(example.path) == true)
    state.selectConfiguration(base)
    #expect(state.configuration?.tabs.map(\.id) == ["base"])
    try FileManager.default.removeItem(at: base)
    state.refreshConfigurations()
    #expect(state.configURL == example)
    #expect(state.configurationFiles == [example])
    try FileManager.default.removeItem(at: example)
    state.refreshConfigurations()
    #expect(state.configurationFiles.isEmpty)
    #expect(state.configuration == nil)
}

@MainActor
@Test func exampleOnlyInstallationLoadsExampleAndSelectorExposesCopyablePaths() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let example = directory.appending(path: "config.example.yaml")
    try "tabs: [{id: demo, title: Demo, buttons: []}]".write(to: example, atomically: true, encoding: .utf8)
    let state = AppState(requireStopConfirmation: false, configURL: directory.appending(path: "config.yaml"))
    #expect(state.configURL == example)
    #expect(state.configuration?.tabs.first?.id == "demo")
    let coordinator = ConfigurationSelector.Coordinator()
    coordinator.parent = ConfigurationSelector(files: [example], selectedURL: example, select: { _ in })
    let item = try #require(coordinator.makeMenu().items.first)
    #expect(item.toolTip == example.path)
    #expect(item.state == .on)
    let row = try #require(item.view as? ConfigurationMenuRow)
    #expect(row.url == example)
    #expect(row.subviews.count == 2)
}

@MainActor
@Test func selectorHidesRunningProjectsFromOtherConfigurations() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let base = directory.appending(path: "config.yaml")
    let example = directory.appending(path: "config.example.yaml")
    try """
    tabs:
      - id: event-search
        title: Event Search
        buttons:
          - id: server
            title: Server
            on_deactivate: {sigint: true, sigkill: true, timeout: 0.2s}
            scripts: [{id: server, title: Server, executable: /bin/sleep, arguments: [60]}]
    """.write(to: base, atomically: true, encoding: .utf8)
    try "tabs: [{id: cosmic, title: Cosmic, buttons: []}]".write(to: example, atomically: true, encoding: .utf8)
    let state = AppState(requireStopConfirmation: false, configURL: base)
    defer { Task { await state.shutdown() } }
    let tab = try #require(state.selectedTab)
    state.startMode(tab.buttons[0], in: tab)
    try await waitUntil { state.runningMode(in: tab) != nil && state.busyTabs.isEmpty }
    let runID = try #require(state.selectedOutputID)
    state.selectConfiguration(example)
    #expect(state.configuration?.tabs.map(\.id) == ["cosmic"])
    #expect(state.visibleScripts.isEmpty)
    #expect(state.selectedOutputID == nil)
    #expect(state.logs[runID]?.status?.isRunning == true)
    state.selectConfiguration(base)
    #expect(state.visibleScripts.map(\.id) == [runID])
    state.selectConfiguration(example)
    await state.stop(runID)
    state.reload()
    #expect(state.configuration?.tabs.map(\.id) == ["cosmic"])
    #expect(state.visibleScripts.isEmpty)
    await state.shutdown()
}

@MainActor
@Test func editingConfigurationPriorityRefreshesSelectorWithoutSwitchingSelection() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let base = directory.appending(path: "config.yaml")
    let ringcentral = directory.appending(path: "config.ringcentral.yaml")
    try "tabs: [{id: base, title: Base, buttons: []}]".write(to: base, atomically: true, encoding: .utf8)
    try "sort_order: 0\ntabs: []".write(to: ringcentral, atomically: true, encoding: .utf8)
    let state = AppState(requireStopConfirmation: false, configURL: base)
    #expect(state.configurationFiles == [ringcentral, base])
    #expect(state.configURL == base)
    try "sort_order: -1\ntabs: [{id: base, title: Base, buttons: []}]".write(to: base, atomically: true, encoding: .utf8)
    state.refreshConfigurations()
    #expect(state.configurationFiles == [base, ringcentral])
    #expect(state.configURL == base)
    #expect(state.configuration?.sortOrder == -1)
}

@MainActor
@Test func repeatedSelectorUpdatesNeverInsertDuplicateHeadingItems() {
    let files = ["config.ringcentral.yaml", "config.example.yaml"].map {
        URL(fileURLWithPath: "/tmp/selector-regression/\($0)")
    }
    let button = NSPopUpButton(frame: .zero, pullsDown: false)
    let coordinator = ConfigurationSelector.Coordinator()
    for index in 0..<30 {
        let selected = files[index % files.count]
        coordinator.parent = ConfigurationSelector(files: files, selectedURL: selected, select: { _ in })
        coordinator.update(button)
        #expect(button.numberOfItems == files.count)
        #expect(button.menu?.items.compactMap { $0.representedObject as? URL } == files)
        #expect(button.title == selected.lastPathComponent)
        #expect(button.selectedItem?.representedObject as? URL == selected)
    }
    coordinator.parent = ConfigurationSelector(files: [], selectedURL: files[0], select: { _ in })
    coordinator.update(button)
    #expect(button.numberOfItems == 0)
    #expect(!button.isEnabled)
    coordinator.parent = ConfigurationSelector(files: files, selectedURL: files[1], select: { _ in })
    coordinator.update(button)
    #expect(button.numberOfItems == files.count)
    #expect(button.title == files[1].lastPathComponent)
}

@MainActor
@Test func aliasReloadUpdatesRunningProcessWithoutRestartingOrRewritingOutput() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appending(path: "config.yaml")
    let yaml = """
    tabs:
      - id: cosmic
        title: Cosmic Archive
        buttons:
          - id: mock
            title: Mock
            on_deactivate: {sigint: true, sigkill: true, timeout: 0.2s}
            scripts:
              - id: frontend
                title: Frontend · :4010
                executable: /bin/sh
                arguments: [-c, 'echo http://localhost:4010/; exec /bin/sleep 30']
                cwd: \(directory.path)
                url_aliases:
                  - from: http://localhost:4010
                    to: https://cosmic-archive.test
    """
    try yaml.write(to: file, atomically: true, encoding: .utf8)
    let state = AppState(requireStopConfirmation: false, configURL: file)
    defer { Task { await state.shutdown() } }
    let tab = try #require(state.selectedTab)
    state.startMode(tab.buttons[0], in: tab)
    try await waitUntil {
        state.logs.values.contains { $0.latestRunningLink?.host == "cosmic-archive.test" }
    }
    let run = try #require(state.runs.first)
    let status = state.logs[run.id]?.status
    let raw = state.logs[run.id]?.buffer.string
    try yaml.replacingOccurrences(of: "https://cosmic-archive.test", with: "https://archive.test")
        .write(to: file, atomically: true, encoding: .utf8)
    state.reload()
    try await waitUntil { !state.discoveringProcesses }
    #expect(state.runs.count == 1)
    #expect(state.logs[run.id]?.status == status)
    #expect(state.logs[run.id]?.buffer.string == raw)
    #expect(state.logs[run.id]?.latestRunningLink?.absoluteString == "https://archive.test/")
    state.reloadRun(run.id)
    try await waitUntil {
        state.restartingRuns.isEmpty && state.logs[run.id]?.latestRunningLink?.absoluteString == "https://archive.test/"
    }
    await state.stop(run.id)
    try await waitUntil { state.logs[run.id]?.status?.isRunning == false }
    state.startRun(run.id)
    try await waitUntil {
        state.startingRuns.isEmpty && state.logs[run.id]?.latestRunningLink?.absoluteString == "https://archive.test/"
    }
    let restartedStatus = state.logs[run.id]?.status
    let withoutAlias = yaml.components(separatedBy: "url_aliases:")[0]
    try withoutAlias.write(to: file, atomically: true, encoding: .utf8)
    state.reload()
    try await waitUntil { !state.discoveringProcesses }
    #expect(state.logs[run.id]?.urlAliases.isEmpty == true)
    #expect(state.logs[run.id]?.latestRunningLink?.absoluteString == "http://localhost:4010/")
    #expect(state.logs[run.id]?.status == restartedStatus)
    await state.shutdown()
}
