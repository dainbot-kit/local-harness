import Foundation
import HarnessCore
import MCP
#if canImport(System)
import System
#else
@preconcurrency import SystemPackage
#endif

/// Spawns the stdio MCP servers listed in adapters/mcp-stdio/adapter.json and talks to them with the official MCP Swift SDK.
public actor MCPHub: ToolProvider {
    struct Session { let client: Client; let process: Process; let stdin: Pipe; let stdout: Pipe }
    let servers: [String: MCPServerSpec]
    let env: [String: String]
    var sessions: [String: Session] = [:]
    var cache: (tools: [ToolSpec], errors: [String: String])?

    public init(servers: [String: MCPServerSpec], env: [String: String] = ProcessInfo.processInfo.environment) { self.servers = servers; self.env = env }

    func session(_ name: String) async throws -> Session {
        if let s = sessions[name], s.process.isRunning { return s }
        guard let spec = servers[name] else { throw HarnessError.notEnabled(name) }
        let p = Process(), inPipe = Pipe(), outPipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = [spec.command] + (spec.args ?? [])
        var e = env.merging(spec.env ?? [:]) { $1 }
        e["PATH"] = (e["PATH"].map { $0 + ":" } ?? "") + "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"   // GUI apps start with a minimal PATH
        p.environment = e
        p.standardInput = inPipe; p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        let transport = StdioTransport(input: FileDescriptor(rawValue: outPipe.fileHandleForReading.fileDescriptor),
                                       output: FileDescriptor(rawValue: inPipe.fileHandleForWriting.fileDescriptor))
        let client = Client(name: "local-harness", version: "1.0.0")
        _ = try await client.connect(transport: transport)
        let s = Session(client: client, process: p, stdin: inPipe, stdout: outPipe)
        sessions[name] = s
        return s
    }

    public func listTools() async -> (tools: [ToolSpec], errors: [String: String]) {
        if let cache { return cache }
        var tools: [ToolSpec] = [], errors: [String: String] = [:]
        for name in servers.keys.sorted() {
            do {
                let s = try await session(name)
                var cursor: String? = nil
                repeat {
                    let page = try await s.client.listTools(cursor: cursor)
                    for t in page.tools {
                        tools.append(ToolSpec(server: name, name: t.name, description: t.description ?? "", inputSchema: (try? JSONValue.from(t.inputSchema)) ?? .null))
                    }
                    cursor = page.nextCursor
                } while cursor != nil
            } catch { errors[name] = "\(error)" }
        }
        cache = (tools, errors)
        return (tools, errors)
    }

    public func callTool(server: String, tool: String, arguments: JSONValue) async throws -> (text: String, isError: Bool) {
        let s = try await session(server)
        let args = try arguments.to([String: Value].self)
        let result: (content: [Tool.Content], isError: Bool?) = try await s.client.callTool(name: tool, arguments: args)
        let text = result.content.map { c -> String in
            if case .text(let t, _, _) = c { return t }
            return "[non-text content]"
        }.joined(separator: "\n")
        return (text, result.isError ?? false)
    }

    public func refresh() { cache = nil }

    public func shutdown() async {
        for (_, s) in sessions { await s.client.disconnect(); if s.process.isRunning { s.process.terminate() } }
        sessions = [:]
    }
}
