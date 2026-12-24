import Foundation

/// A display-only origin mapping; routing and certificate setup are external.
public struct URLAlias: Codable, Equatable, Sendable {
    public let from: String
    public let to: String

    public init(from: String, to: String) {
        self.from = from
        self.to = to
    }

    var isValid: Bool { Self.origin(from) != nil && Self.origin(to) != nil }

    var sourceOriginKey: String {
        guard let origin = Self.origin(from) else { return from }
        return Self.key(origin)
    }

    public func resolve(_ url: URL) -> URL? {
        guard let source = Self.origin(from), var target = Self.origin(to),
              let original = URLComponents(url: url, resolvingAgainstBaseURL: false),
              original.user == nil, original.password == nil,
              Self.key(source) == Self.key(original) else { return nil }
        target.percentEncodedPath = original.percentEncodedPath
        target.percentEncodedQuery = original.percentEncodedQuery
        target.percentEncodedFragment = original.percentEncodedFragment
        guard let result = target.url, result != url else { return nil }
        return result
    }

    private static func origin(_ value: String) -> URLComponents? {
        guard value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              let components = URLComponents(string: value),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.path.isEmpty || components.path == "/",
              components.query == nil, components.fragment == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true,
              components.url != nil else { return nil }
        return components
    }

    private static func key(_ components: URLComponents) -> String {
        let scheme = components.scheme?.lowercased() ?? ""
        var host = components.host?.lowercased() ?? ""
        if ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) { host = "localhost" }
        let port = components.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }
}
