import Foundation

public struct MCPServerSpec: Codable, Sendable, Hashable {
    public var enabled: Bool?
    public var command: String
    public var args: [String]?
    public var env: [String: String]?
    public var source: String?
}

/// harness.config.json: core settings only (everything else lives in adapters/<id>/adapter.json).
public struct HarnessConfig: Codable, Sendable {
    public struct Core: Codable, Sendable { public var tick_s: Double?; public var poll_s: Double?; public var adapters_dir: String?; public var state_file: String?; public var event_log: String? }
    public var name: String
    public var api_url: String?
    public var core: Core?
    public init(name: String, api_url: String? = nil, core: Core? = nil) { self.name = name; self.api_url = api_url; self.core = core }
    public var backendURL: URL { URL(string: api_url ?? "http://127.0.0.1:8767") ?? URL(string: "http://127.0.0.1:8767")! }
}

/// adapters/<id>/adapter.json (the extension manifest).
public struct AdapterManifest: Codable, Sendable {
    public var id: String
    public var version: String?
    public var kind: String
    public var entry: JSONValue?
    public var provides: [String]?
    public var subscribes: [String]?
    public var writes: [String]?
    public var config: JSONValue?
}

public enum ConfigLoader {
    /// ~/LocalHarness unless HARNESS_HOME is set.
    public static func harnessHome(_ env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let h = env["HARNESS_HOME"], !h.isEmpty { return URL(fileURLWithPath: h) }
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("LocalHarness")
        #else
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("LocalHarness")
        #endif
    }

    /// Process env + HARNESS_HOME/.env (process env wins). Values never logged.
    public static func environment(home: URL) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["HARNESS_HOME"] = home.path
        if let text = try? String(contentsOf: home.appendingPathComponent(".env"), encoding: .utf8) {
            for line in text.split(separator: "\n") {
                let l = line.trimmingCharacters(in: .whitespaces)
                guard !l.hasPrefix("#"), let eq = l.firstIndex(of: "=") else { continue }
                let k = String(l[..<eq]).trimmingCharacters(in: .whitespaces)
                let v = String(l[l.index(after: eq)...]).trimmingCharacters(in: CharacterSet(charactersIn: " \""))
                if env[k] == nil { env[k] = v }
            }
        }
        return env
    }

    /// Expands ${VAR} and ${VAR:-default} like the Python backend does.
    public static func expand(_ s: String, env: [String: String]) -> String {
        var out = ""; var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "$", s.index(after: i) < s.endIndex, s[s.index(after: i)] == "{", let close = s[i...].firstIndex(of: "}") {
                let body = String(s[s.index(i, offsetBy: 2)..<close])
                let parts = body.components(separatedBy: ":-")
                let v = env[parts[0]].flatMap { $0.isEmpty ? nil : $0 } ?? (parts.count > 1 ? parts[1...].joined(separator: ":-") : "")
                out += v; i = s.index(after: close)
            } else { out.append(s[i]); i = s.index(after: i) }
        }
        return out
    }

    static func expandJSON(_ v: JSONValue, env: [String: String]) -> JSONValue {
        switch v {
        case .string(let s): return .string(expand(s, env: env))
        case .array(let a): return .array(a.map { expandJSON($0, env: env) })
        case .object(let o): return .object(o.mapValues { expandJSON($0, env: env) })
        default: return v
        }
    }

    public static func load(home: URL = harnessHome()) throws -> HarnessConfig {
        let env = environment(home: home)
        let raw = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: home.appendingPathComponent("harness.config.json")))
        return try expandJSON(raw, env: env).to(HarnessConfig.self)
    }

    public static func manifest(_ id: String, home: URL = harnessHome()) throws -> AdapterManifest {
        let raw = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: home.appendingPathComponent("adapters/\(id)/adapter.json")))
        return try expandJSON(raw, env: environment(home: home)).to(AdapterManifest.self)
    }

    /// Enabled stdio MCP servers from the mcp-stdio adapter manifest.
    public static func mcpServers(home: URL = harnessHome()) throws -> [String: MCPServerSpec] {
        let m = try manifest("mcp-stdio", home: home)
        let all = try (m.config?["servers"] ?? .object([:])).to([String: MCPServerSpec].self)
        return all.filter { $0.value.enabled ?? false }
    }
}
