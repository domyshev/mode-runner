import Foundation
import Testing
@testable import ModeRunnerCore

@Test func aliasesPreserveEncodedPathQueryAndFragmentAcrossLoopbackAddresses() throws {
    let alias = URLAlias(from: "http://localhost:4010", to: "https://cosmic-archive.test")
    for host in ["localhost", "127.0.0.1", "[::1]"] {
        let url = try #require(URL(string: "http://\(host):4010/a%20b?q=a%2Fb&next=%23x#section%202"))
        #expect(alias.resolve(url)?.absoluteString == "https://cosmic-archive.test/a%20b?q=a%2Fb&next=%23x#section%202")
    }
    for value in ["http://localhost:4015/", "https://localhost:4010/", "http://localhost.example:4010/",
                  "http://example.com:4010/", "http://user@localhost:4010/"] {
        #expect(alias.resolve(try #require(URL(string: value))) == nil)
    }
    let defaultPort = URLAlias(from: "http://LOCALHOST:80/", to: "https://cosmic-archive.test:8443/")
    #expect(defaultPort.resolve(try #require(URL(string: "http://localhost/path")))?.absoluteString == "https://cosmic-archive.test:8443/path")
    #expect(URLAlias(from: "https://cosmic-archive.test", to: "https://cosmic-archive.test")
        .resolve(try #require(URL(string: "https://cosmic-archive.test/"))) == nil)
}

@Test func aliasConfigurationSurvivesRelativePathResolutionAndCodableRoundTrip() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let yaml = """
    tabs:
      - id: cosmic
        title: Cosmic Archive
        buttons:
          - id: mock
            title: Mock
            scripts:
              - id: frontend
                title: Frontend
                command: yarn dev:mock
                cwd: .
                url_aliases:
                  - from: http://localhost:4010
                    to: https://cosmic-archive.test
              - id: legacy
                title: Legacy
                command: echo hello
    """
    let file = directory.appending(path: "config.yaml")
    try yaml.write(to: file, atomically: true, encoding: .utf8)
    let config = try ConfigurationLoader().load(from: file)
    let script = config.tabs[0].buttons[0].scripts[0]
    #expect(script.cwd == directory.path)
    #expect(script.urlAliases == [URLAlias(from: "http://localhost:4010", to: "https://cosmic-archive.test")])
    #expect(config.tabs[0].buttons[0].scripts[1].urlAliases.isEmpty)
    #expect(try JSONDecoder().decode(RunnerScript.self, from: JSONEncoder().encode(script)) == script)
}

@Test func invalidAliasOriginsAndEquivalentDuplicateSourcesAreRejected() throws {
    for value in ["", "file:///tmp/site", "https://", "https://user:secret@example.test",
                  "http://localhost:4010/path", "https://example.test?x=1", "https://example.test#fragment",
                  " https://example.test", "https://example.test:0", "https://example.test:65536"] {
        for alias in [URLAlias(from: value, to: "https://cosmic-archive.test"),
                      URLAlias(from: "http://localhost:4010", to: value)] {
            #expect(throws: ConfigurationError.self) { try aliasConfiguration([alias]).validated() }
        }
    }
    #expect(throws: ConfigurationError.self) {
        try aliasConfiguration([
            URLAlias(from: "http://localhost:4010", to: "https://one.test"),
            URLAlias(from: "http://127.0.0.1:4010/", to: "https://two.test"),
        ]).validated()
    }
}

private func aliasConfiguration(_ aliases: [URLAlias]) -> RunnerConfiguration {
    RunnerConfiguration(tabs: [RunnerTab(id: "demo", title: "Demo", buttons: [
        RunnerMode(id: "mock", title: "Mock", scripts: [
            RunnerScript(id: "web", title: "Web", command: "echo hello", urlAliases: aliases),
        ]),
    ])])
}
