import Foundation

public enum ModeDiscovery {
    public struct Result: Sendable {
        public let matches: [ModeScriptKey: DiscoveredProcess]
        public let ambiguous: Set<ModeScriptKey>
    }

    /// The registry owns managed process trees. External roots must identify one
    /// configured script unambiguously, even when several modes use similar commands.
    public static func discover(in configuration: RunnerConfiguration, snapshot: [DiscoveredProcess],
                                excluding managed: Set<ProcessIdentity>) -> Result {
        let processesByPID = Dictionary(uniqueKeysWithValues: snapshot.map { ($0.identity.pid, $0) })
        let external = snapshot.filter { process in
            var ancestor: DiscoveredProcess? = process
            var visited: Set<Int32> = []
            while let current = ancestor, visited.insert(current.identity.pid).inserted {
                if managed.contains(current.identity) { return false }
                ancestor = processesByPID[current.parentPID]
            }
            return true
        }
        var candidates: [ModeScriptKey: [DiscoveredProcess]] = [:]
        var useCount: [ProcessIdentity: Int] = [:]
        for tab in configuration.tabs {
            for mode in tab.buttons where mode.source == nil {
                for script in mode.scripts {
                    let roots = ProcessDiscovery.roots(matching: script, in: external)
                    guard !roots.isEmpty else { continue }
                    let key = ModeScriptKey(projectID: tab.id, modeID: mode.id, scriptID: script.id)
                    candidates[key] = roots
                    for root in roots { useCount[root.identity, default: 0] += 1 }
                }
            }
        }
        var matches: [ModeScriptKey: DiscoveredProcess] = [:]
        var ambiguous: Set<ModeScriptKey> = []
        for (key, roots) in candidates {
            if roots.count == 1, useCount[roots[0].identity] == 1 { matches[key] = roots[0] }
            else { ambiguous.insert(key) }
        }
        return Result(matches: matches, ambiguous: ambiguous)
    }
}

public func configuredLocalURL(for script: RunnerScript) -> URL? {
    // Existing configurations annotate script titles with explicit ports, e.g. "Dev · :3010".
    let titlePattern = #"(?:^|[\s·•])p?:\s*([0-9]{1,5})(?=$|[\s·•])"#
    let argumentPattern = #"(?:^|\s)--port(?:=|\s+)([0-9]{1,5})(?=$|\s)"#
    func port(in text: String, pattern: String) -> Int? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text), let value = Int(text[range]),
              (1...65535).contains(value) else { return nil }
        return value
    }
    let titlePort = port(in: script.title, pattern: titlePattern) ??
        port(in: script.title, pattern: #"[·•]\s*([0-9]{1,5})\s*$"#)
    let commandPort = port(in: script.command ?? script.arguments.joined(separator: " "), pattern: argumentPattern)
    let environmentPort = script.environment["PORT"].flatMap(Int.init).flatMap { (1...65535).contains($0) ? $0 : nil }
    guard let value = titlePort ?? commandPort ?? environmentPort else { return nil }
    return URL(string: "http://localhost:\(value)/")
}
