import Foundation
import HarnessCore
import HarnessMCP

// harness-cli (macOS/Linux):
//   status | state | watch [seconds] | approve <tool_call_id> | deny <tool_call_id>   (state API; approve/deny is the only write)
//   adapters                                                                        (adapter manifests on disk vs. loaded in state)
//   tools | call <server> <tool> '<json>'                                           (direct MCP diagnostics via the official MCP Swift SDK)
let args = Array(CommandLine.arguments.dropFirst())
let home = ConfigLoader.harnessHome()
let env = ConfigLoader.environment(home: home)
let config = (try? ConfigLoader.load(home: home)) ?? HarnessConfig(name: "Local Harness", api_url: nil, core: nil)
let token = (try? String(contentsOf: home.appendingPathComponent(".api_token"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
let api = StateClient(base: env["HARNESS_URL"].flatMap(URL.init(string:)) ?? config.backendURL, token: env["HARNESS_TOKEN"] ?? token)

func line(_ s: HarnessState) -> String {
    let loaded = (s.adapters ?? [:]).filter { $0.value.status == "loaded" }.keys.sorted()
    let mcp = (s.mcp ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key):\($0.value.status)" }
    return "rev=\(s.revision) core=\(s.core?.status ?? "?") agent=\(s.agent?.status ?? "?") \"\(s.agent?.headline ?? "")\" model=\(s.modelName ?? "?") requests=\(s.requests?.count ?? 0) pending_approvals=\(s.pendingApprovals.map(\.id)) index=\(s.index?.status ?? "?")/\(s.index?.files_total ?? 0) mcp=\(mcp) adapters=\(loaded)"
}

switch args.first ?? "status" {
case "status":
    do { print(line(try await api.state())) } catch { print("backend unreachable at \(api.base): \(error)"); exit(1) }
case "state":
    let s = try await api.state(); let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
    print(String(decoding: try e.encode(s), as: UTF8.self))
case "watch":
    let until = Date().addingTimeInterval(Double(args.count > 1 ? args[1] : "60") ?? 60)
    var s = try await api.state(); var last = max(0, s.revision - 15)
    print(line(s))
    while Date() < until {
        for ev in try await api.events(after: last) { last = ev.seq; if let t = ev.timelineText { print("#\(ev.seq) \(ev.ts.dropFirst(11).prefix(8)) [\(ev.actor)] \(t)") } }
        s = try await api.state(since: s.revision, wait: Int(min(25, max(1, until.timeIntervalSinceNow))))
    }
    print(line(s))
case "approve", "deny":
    guard args.count > 1 else { print("usage: \(args[0]) <tool_call_id>"); exit(2) }
    try await api.decide(approvalID: args[1], approve: args[0] == "approve"); print("\(args[0] == "approve" ? "approved" : "denied") \(args[1])")
case "adapters":
    let dir = home.appendingPathComponent("adapters")
    let ids = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix("_") && !$0.hasPrefix(".") }.sorted()
    let live = (try? await api.state())?.adapters ?? [:]
    for id in ids { if let m = try? ConfigLoader.manifest(id, home: home) { print("\(id)\t\(m.kind)\t\(live[id]?.status ?? "not running")\tsubscribes=\(m.subscribes ?? [])\twrites=\(m.writes ?? [])") } }
case "tools":
    let hub = MCPHub(servers: (try? ConfigLoader.mcpServers(home: home)) ?? [:], env: env)
    let (tools, errors) = await hub.listTools()
    for t in tools { print("\(t.qualifiedName)\t\(t.description.prefix(70))") }
    for (k, v) in errors { print("ERROR \(k): \(v)") }
    await hub.shutdown()
case "call":
    guard args.count >= 3 else { print("usage: call <server> <tool> '<json>'"); exit(2) }
    let hub = MCPHub(servers: (try? ConfigLoader.mcpServers(home: home)) ?? [:], env: env)
    let r = try await hub.callTool(server: args[1], tool: args[2], arguments: JSONValue.parse(args.count > 3 ? args[3] : "{}") ?? .object([:]))
    print("isError=\(r.isError)\n\(r.text)")
    await hub.shutdown()
default:
    print("usage: harness-cli status | state | watch [seconds] | approve <id> | deny <id> | adapters | tools | call <server> <tool> '<json>'")
}
