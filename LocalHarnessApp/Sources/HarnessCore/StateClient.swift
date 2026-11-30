import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Talks to the backend's read-mostly API. Reads: state (long-poll), events. The only write: approve/deny.
public struct StateClient: Sendable {
    public var base: URL
    public var token: String?
    public init(base: URL, token: String? = nil) { self.base = base; self.token = token }

    var headers: [String: String] { token.map { ["Authorization": "Bearer \($0)", "X-Client": "LocalHarnessMonitor"] } ?? [:] }

    /// Returns as soon as revision > since (server waits up to `wait` seconds).
    public func state(since: Int = -1, wait: Int = 25) async throws -> HarnessState {
        var c = URLComponents(url: base.appendingPathComponent("api/state"), resolvingAgainstBaseURL: false)!
        if since >= 0 { c.queryItems = [URLQueryItem(name: "since", value: String(since)), URLQueryItem(name: "wait", value: String(wait))] }
        return try await HTTP.json(c.url!, headers: headers, timeout: TimeInterval(wait + 10)).to(HarnessState.self)
    }

    public func events(after: Int = 0, limit: Int = 300) async throws -> [HarnessEvent] {
        var c = URLComponents(url: base.appendingPathComponent("api/events"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "after", value: String(after)), URLQueryItem(name: "limit", value: String(limit))]
        return try await HTTP.json(c.url!, headers: headers, timeout: 20).to([HarnessEvent].self)
    }

    /// approvalID = the tool_call id with status needs_approval.
    public func decide(approvalID: String, approve: Bool) async throws {
        _ = try await HTTP.json(base.appendingPathComponent("api/approvals/\(approvalID)/\(approve ? "approve" : "deny")"), method: "POST", body: .object([:]), headers: headers, timeout: 20)
    }
}
