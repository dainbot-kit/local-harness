import Foundation

/// Anything that can list and call MCP tools (implemented by HarnessMCP.MCPHub).
public protocol ToolProvider: Sendable {
    func listTools() async -> (tools: [ToolSpec], errors: [String: String])
    func callTool(server: String, tool: String, arguments: JSONValue) async throws -> (text: String, isError: Bool)
}

public enum Glob {
    /// fnmatch-style match supporting * and ? (same rule as approval.auto_approve in the backend).
    public static func match(_ pattern: String, _ s: String) -> Bool {
        let p = Array(pattern), t = Array(s)
        func m(_ i: Int, _ j: Int) -> Bool {
            if i == p.count { return j == t.count }
            if p[i] == "*" { return m(i + 1, j) || (j < t.count && m(i, j + 1)) }
            return j < t.count && (p[i] == "?" || p[i] == t[j]) && m(i + 1, j + 1)
        }
        return m(0, 0)
    }
}
