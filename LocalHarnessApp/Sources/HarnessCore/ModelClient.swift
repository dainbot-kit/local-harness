import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct ToolSpec: Sendable, Hashable {
    public var server: String, name: String, description: String, inputSchema: JSONValue
    public init(server: String, name: String, description: String, inputSchema: JSONValue) {
        self.server = server; self.name = name; self.description = description; self.inputSchema = inputSchema
    }
    /// Model-facing name, e.g. files__search_files (same convention as the Python backend).
    public var qualifiedName: String { "\(server)__\(name)" }
    public var openAI: JSONValue {
        .object(["type": .string("function"), "function": .object([
            "name": .string(qualifiedName), "description": .string(String(description.prefix(1000))),
            "parameters": inputSchema == .null ? .object(["type": .string("object"), "properties": .object([:])]) : inputSchema])])
    }
}

public struct ToolCall: Sendable, Hashable { public var id: String; public var name: String; public var arguments: JSONValue }
public struct ChatReply: Sendable { public var content: String; public var toolCalls: [ToolCall]; public var raw: JSONValue }

public enum HTTP {
    public static func json(_ url: URL, method: String = "GET", body: JSONValue? = nil, headers: [String: String] = [:], timeout: TimeInterval = 600) async throws -> JSONValue {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
        if let body { req.httpBody = try JSONEncoder().encode(body) }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw HarnessError.http(code, String(decoding: data.prefix(400), as: UTF8.self)) }
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }
}

public enum HarnessError: Error, CustomStringConvertible {
    case http(Int, String), badReply(String), notEnabled(String)
    public var description: String {
        switch self {
        case .http(let c, let b): return "HTTP \(c): \(b)"
        case .badReply(let s): return "bad model reply: \(s)"
        case .notEnabled(let s): return "MCP server '\(s)' is not enabled"
        }
    }
}

/// OpenAI-compatible chat client (Ollama at 127.0.0.1:11434/v1 by default).
public struct ModelClient: Sendable {
    public var baseURL: String, apiKey: String, model: String, numCtx: Int
    public init(baseURL: String, apiKey: String = "local", model: String, numCtx: Int = 16384) { self.baseURL = baseURL; self.apiKey = apiKey; self.model = model; self.numCtx = numCtx }

    public func chat(_ messages: [JSONValue], tools: [ToolSpec] = []) async throws -> ChatReply {
        var body: [String: JSONValue] = ["model": .string(model), "messages": .array(messages), "temperature": .number(0.2),
                                         "options": .object(["num_ctx": .number(Double(numCtx))])]
        if !tools.isEmpty { body["tools"] = .array(tools.map(\.openAI)) }
        let url = URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/chat/completions")!
        let r = try await HTTP.json(url, method: "POST", body: .object(body), headers: ["Authorization": "Bearer \(apiKey)"])
        guard let msg = r["choices"]?.array?.first?["message"] else { throw HarnessError.badReply(r.compact.prefix(300).description) }
        let calls: [ToolCall] = (msg["tool_calls"]?.array ?? []).compactMap { c in
            guard let f = c["function"], let name = f["name"]?.string else { return nil }
            let args: JSONValue = f["arguments"]?.string.flatMap(JSONValue.parse) ?? f["arguments"] ?? .object([:])
            return ToolCall(id: c["id"]?.string ?? name, name: name, arguments: args)
        }
        return ChatReply(content: msg["content"]?.string ?? "", toolCalls: calls, raw: msg)
    }

    public func reachable() async -> Bool {
        let url = URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/models")!
        return (try? await HTTP.json(url, timeout: 5)) != nil
    }
}
