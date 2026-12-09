import Foundation

/// Swift mirror of state.schema.json (v2). STATE IS TRUTH: clients only render this and send approve/deny.
/// Everything not owned by the core is optional so new adapters can add keys without breaking old clients.
public struct HarnessState: Codable, Sendable, Equatable {
    public var schema_version: Int
    public var revision: Int
    public var updated_at: String
    public var core: CoreStatus?
    public var adapters: [String: AdapterStatus]?
    public var agent: AgentStatus?
    public var goals: [Goal]?
    public var goals_progress: [String: GoalProgress]?
    public var requests: [String: RequestRecord]?
    public var tool_calls: [String: ToolCallRecord]?
    public var mcp: [String: MCPStatus]?
    public var models: [String: ModelStatus]?
    public var index: IndexStatus?
    public var notifications: [Notice]?
    public var steps: [String: [Step]]?
    public var sandboxes: [String: SandboxRecord]?

    /// Approval cards = tool calls the agent (or mac-operator) parked as needs_approval.
    public var pendingApprovals: [ToolCallRecord] { (tool_calls ?? [:]).values.filter { $0.status == "needs_approval" }.sorted { ($0.requested_at ?? "") < ($1.requested_at ?? "") } }
    public var sortedRequests: [RequestRecord] { (requests ?? [:]).values.sorted { ($0.updated_at ?? "") > ($1.updated_at ?? "") } }
    /// The task the numbered step timeline follows: the running request, else the most recently updated one with steps.
    public var focusRequestID: String? {
        if let c = agent?.current_request, steps?[c] != nil { return c }
        return sortedRequests.first { !(steps?[$0.id] ?? []).isEmpty }?.id
    }
    public var modelName: String? { models?.values.first(where: { $0.reachable == true })?.model ?? models?.values.first?.model }
}

public struct CoreStatus: Codable, Sendable, Equatable { public var status: String; public var watch_mode: String?; public var started_at: String?; public var pid: Int? }
public struct AdapterStatus: Codable, Sendable, Equatable {
    public var status: String; public var kind: String?; public var version: String?; public var provides: [String]?; public var error: String?; public var loaded_at: String?
}
public struct AgentStatus: Codable, Sendable, Equatable {
    public var status: String          // idle | working | waiting_approval | error | offline
    public var headline: String?
    public var current_request: String?
}
public struct Goal: Codable, Sendable, Equatable, Identifiable { public var id: String; public var name: String; public var goal: String; public var request_ids: [String]? }
public struct GoalProgress: Codable, Sendable, Equatable { public var name: String?; public var total: Double; public var done: Double; public var percent: Double }

public struct RequestRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var primitive: String?
    public var goal_id: String?
    public var goal: String
    public var current_state: String?
    public var action: String?
    public var expected_result: String?
    public var actual_result: String?
    public var status: String          // READY | RUNNING | DONE | FAILED | BLOCKED
    public var evidence: [String]
    public var next_action: String?
    public var attempts: Int
    public var last_error: String?
    public var waiting_tools: [String]?
    public var updated_at: String?
}

/// One tool call. Status: queued | needs_approval | approved | running | done | failed | denied.
public struct ToolCallRecord: Codable, Sendable, Equatable, Identifiable {
    public struct Attempt: Codable, Sendable, Equatable { public var method: String; public var ok: Bool; public var detail: String? }
    public var id: String
    public var request_id: String?
    public var server: String
    public var tool: String
    public var arguments: JSONValue?
    public var reason: String?
    public var status: String
    public var requested_at: String?
    public var decided_at: String?
    public var decided_by: String?
    public var result: String?
    public var method_used: String?    // mac-operator: accessibility | applescript | shortcuts | ocr_cgevent
    public var attempts: [Attempt]?
    public var qualifiedName: String { "\(server)__\(tool)" }
}

public struct MCPStatus: Codable, Sendable, Equatable { public var enabled: Bool?; public var status: String; public var tools: [String]?; public var error: String?; public var adapter: String? }
public struct ModelStatus: Codable, Sendable, Equatable { public var model: String?; public var reachable: Bool?; public var base_url: String?; public var checked_at: String? }
public struct IndexStatus: Codable, Sendable, Equatable {
    public var status: String; public var files_total: Int?; public var embeddings: Bool?; public var roots: [String]?; public var last_run_at: String?; public var error: String?
}
/// One numbered step of a task (written by the step-timeline adapter).
public struct Step: Codable, Sendable, Equatable, Identifiable {
    public var seq: Int
    public var ref: String
    public var adapter: String?
    public var action: String
    public var method: String?
    public var status: String          // pending | running | done | failed
    public var started_at: String
    public var ended_at: String?
    public var duration_ms: Int?
    public var summary: String?
    public var tool_call_id: String?
    public var id: String { ref }
    public var durationText: String? {
        guard let d = duration_ms else { return nil }
        return d < 1000 ? "\(d) ms" : String(format: "%.1f s", Double(d) / 1000)
    }
}

/// sandbox adapter record: isolated run + diff; promotion needs approval.
public struct SandboxRecord: Codable, Sendable, Equatable, Identifiable {
    public struct Diff: Codable, Sendable, Equatable { public var added: [String]?; public var modified: [String]?; public var deleted: [String]?; public var files_changed: Int?; public var patch_head: String? }
    public struct Promotion: Codable, Sendable, Equatable { public var status: String; public var at: String?; public var files: [String]? }
    public var id: String
    public var request_id: String?
    public var source: String
    public var engine: String
    public var command: String?
    public var status: String
    public var exit_code: Int?
    public var duration_ms: Int?
    public var output_tail: String?
    public var diff: Diff?
    public var promotion: Promotion?
}

public struct Notice: Codable, Sendable, Equatable { public var at: String?; public var level: String?; public var text: String }

/// One line of the append-only events.jsonl audit log.
public struct HarnessEvent: Codable, Sendable, Equatable, Identifiable {
    public var seq: Int; public var ts: String; public var type: String; public var actor: String; public var data: JSONValue
    public var id: Int { seq }
    func s(_ k: String) -> String { data[k]?.string ?? "" }
    func clip(_ k: String) -> String { String(s(k).prefix(140)) }
    /// Core adapter events carry the adapter id only inside paths ("adapters.<id>").
    var adapterName: String {
        let a = s("adapter"); if !a.isEmpty { return a }
        return (data["paths"]?.array ?? []).compactMap { $0.string }.first { $0.hasPrefix("adapters.") }.map { String($0.dropFirst("adapters.".count)) } ?? ""
    }

    /// Grok-Bot-style thread text for an event; nil = not shown in the timeline (model polls, per-step noise).
    public var timelineText: String? {
        let rid = s("request_id")
        switch type {
        case "request.created": return "New request \(rid)"
        case "request.running": return "Started \(rid)"
        case "request.resumed": return "Resumed \(rid)"
        case "request.finished": return "Finished \(rid): \(s("status"))"
        case "request.error": return "Error on \(rid)"
        case "request.retry": return "Retrying \(rid)"
        case "request.denied": return "\(rid) stopped: you denied the tool call"
        case "tool.done": return "\(s("tool")) → \(clip("result"))" + (data["method_used"]?.string.map { " (via \($0))" } ?? "")
        case "tool.failed": return "\(s("tool")) failed: \(clip("result"))"
        case "approval.requested": return "Needs your approval: \(s("tool")) \(data["arguments"]?.compact ?? "")"
        case "approval.approved": return "You approved \(s("tool")) (\(actor))"
        case "approval.denied": return "You denied \(s("tool")) (\(actor))"
        case "index.ok": return "Indexed files: \(data["files_total"].map { $0.compact } ?? "?") total"
        case "index.error": return "File index failed"
        case "adapter.loaded": return "Adapter loaded: \(adapterName)"
        case "adapter.unloaded": return "Adapter unloaded: \(adapterName)"
        case "adapter.error": return "Adapter error: \(adapterName)"
        case "sandbox.finished": return "Sandbox \(s("sandbox_id")) finished (exit \(data["exit_code"].map { $0.compact } ?? "?"))"
        case "sandbox.promoted": return "Sandbox \(s("sandbox_id")) applied to your files"
        case "sandbox.conflict": return "Sandbox \(s("sandbox_id")) not applied: files changed since snapshot"
        case "goals.seeded": return "Goals loaded from your harness"
        case "core.started": return "Core started (\(s("watch_mode")))"
        case "core.stopped": return "Core stopped"
        case "report": return "⚠︎ \(s("text").isEmpty ? s("message") : s("text"))"
        default: return nil
        }
    }
}

public enum OrbState: String, Sendable { case idle, working, waiting, error, offline
    public init(_ s: HarnessState?, reachable: Bool) {
        guard reachable, let s else { self = .offline; return }
        if !s.pendingApprovals.isEmpty { self = .waiting; return }
        if s.core?.status == "stopped" { self = .offline; return }
        switch s.agent?.status { case "working": self = .working; case "error": self = .error; case "offline": self = .offline; default: self = .idle }
    }
}
