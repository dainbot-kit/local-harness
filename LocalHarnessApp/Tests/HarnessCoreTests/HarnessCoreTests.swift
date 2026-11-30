import XCTest
@testable import HarnessCore

final class HarnessCoreTests: XCTestCase {
    func testEnvExpansion() {
        let env = ["HOME": "/Users/testuser", "EMPTY": ""]
        XCTAssertEqual(ConfigLoader.expand("${HOME}/code", env: env), "/Users/testuser/code")
        XCTAssertEqual(ConfigLoader.expand("${LLM_MODEL:-qwen3.8:27b}", env: env), "qwen3.8:27b")
        XCTAssertEqual(ConfigLoader.expand("${EMPTY:-x}", env: env), "x")
    }
    func testGlob() {
        XCTAssertTrue(Glob.match("files__*", "files__search_files"))
        XCTAssertFalse(Glob.match("files__*", "mac__press"))
    }
    func testToolSpecOpenAIShape() {
        let t = ToolSpec(server: "files", name: "search_files", description: "d", inputSchema: .null)
        XCTAssertEqual(t.openAI["function"]?["name"]?.string, "files__search_files")
    }
    func testDecodesV2StateAndOrb() throws {
        let json = #"{"schema_version":2,"revision":7,"updated_at":"t","core":{"status":"running","watch_mode":"fsevents","started_at":"t","pid":1},"adapters":{"mac-operator":{"status":"loaded","kind":"exec","version":"1.0.0","provides":["tools:mac"],"subscribes":[],"writes":[],"loaded_at":"t","error":null}},"agent":{"status":"waiting_approval","headline":"Waiting","current_request":null},"goals":[{"id":"g","name":"G","goal":"x","request_ids":[]}],"goals_progress":{"g":{"name":"G","total":2,"done":1,"by_status":{"DONE":1,"BLOCKED":1},"percent":50}},"requests":{"r1":{"id":"r1","goal":"x","status":"BLOCKED","evidence":[],"attempts":0,"waiting_tools":["t1"],"step":1}},"tool_calls":{"t1":{"id":"t1","request_id":"r1","call_id":"c","server":"mac","tool":"press","arguments":{"app":"Finder"},"status":"needs_approval","requested_at":"t"},"t0":{"id":"t0","server":"mac","tool":"read_ui","status":"done","method_used":"accessibility","attempts":[{"method":"accessibility","ok":true,"detail":"ok"}]}},"mcp":{"files":{"enabled":true,"status":"ok","tools":["search_files"],"error":null,"adapter":"mcp-stdio","tool_schemas":[]}},"models":{"ollama":{"model":"qwen3.8:27b","reachable":true}},"index":{"status":"ok","files_total":3},"notifications":[{"at":"t","level":"error","text":"x"}],"conversations":{},"steps":{"r1":[{"seq":1,"ref":"llm:r1:0","adapter":"ollama","action":"model step 1","method":"qwen3.8:27b","status":"done","started_at":"t","ended_at":"t","duration_ms":1500,"summary":"asked for 1 tool call(s)"},{"seq":2,"ref":"tool:t1","adapter":"mac-operator","action":"mac__press","method":null,"status":"pending","started_at":"t","ended_at":null,"duration_ms":null,"summary":"waiting for your approval","tool_call_id":"t1"}]},"sandboxes":{"s1":{"id":"s1","request_id":"r1","source":"/x","engine":"sandbox-exec","command":"swift test","status":"done","exit_code":0,"duration_ms":10,"diff":{"added":[],"modified":["a"],"deleted":[],"files_changed":1},"promotion":{"status":"none"}}}}"#
        let s = try JSONDecoder().decode(HarnessState.self, from: Data(json.utf8))
        XCTAssertEqual(s.pendingApprovals.map(\.id), ["t1"])
        XCTAssertEqual(s.tool_calls?["t0"]?.method_used, "accessibility")
        XCTAssertEqual(s.modelName, "qwen3.8:27b")
        XCTAssertEqual(s.goals_progress?["g"]?.percent, 50)
        XCTAssertEqual(s.focusRequestID, "r1")
        XCTAssertEqual(s.steps?["r1"]?.map(\.seq), [1, 2]); XCTAssertEqual(s.steps?["r1"]?.first?.durationText, "1.5 s")
        XCTAssertEqual(s.sandboxes?["s1"]?.diff?.files_changed, 1)
        XCTAssertEqual(OrbState(s, reachable: true), .waiting)
        XCTAssertEqual(OrbState(s, reachable: false), .offline)
    }
    func testEventTimelineText() throws {
        let e = try JSONDecoder().decode(HarnessEvent.self, from: Data(#"{"seq":3,"ts":"2026-11-29T03:00:00+0800","type":"approval.requested","actor":"verified-action-agent","data":{"tool":"mac__press","arguments":{"app":"Finder"}}}"#.utf8))
        XCTAssertTrue(e.timelineText!.hasPrefix("Needs your approval: mac__press"))
        let d = try JSONDecoder().decode(HarnessEvent.self, from: Data(#"{"seq":5,"ts":"t","type":"tool.done","actor":"mac-operator","data":{"tool":"mac__read_ui","result":"ok","method_used":"applescript"}}"#.utf8))
        XCTAssertTrue(d.timelineText!.hasSuffix("(via applescript)"))
        let hb = try JSONDecoder().decode(HarnessEvent.self, from: Data(#"{"seq":4,"ts":"t","type":"llm.running","actor":"ollama","data":{}}"#.utf8))
        XCTAssertNil(hb.timelineText)
    }
    func testReadsAdapterManifest() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("lh-swift-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("adapters/mcp-stdio"), withIntermediateDirectories: true)
        try #"{"id":"mcp-stdio","kind":"python","config":{"servers":{"files":{"enabled":true,"command":"python3","args":["${HARNESS_HOME}/f.py"]},"off":{"enabled":false,"command":"x"}}}}"#.write(to: home.appendingPathComponent("adapters/mcp-stdio/adapter.json"), atomically: true, encoding: .utf8)
        let s = try ConfigLoader.mcpServers(home: home)
        XCTAssertEqual(Array(s.keys), ["files"])
        XCTAssertEqual(s["files"]?.args, [home.path + "/f.py"])
    }
}
