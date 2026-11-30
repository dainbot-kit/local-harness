import Foundation
import HarnessCore
#if canImport(Observation)
import Observation
#endif

/// Live mirror of the backend state. Long-polls /api/state and pulls new events into one timeline.
@MainActor @Observable
public final class MonitorModel {
    public var state: HarnessState?
    public var events: [HarnessEvent] = []
    public var reachable = false
    public var lastError: String?
    public var deciding: Set<String> = []
    public var client: StateClient
    private var task: Task<Void, Never>?

    public init(client: StateClient) { self.client = client }

    public var orb: OrbState { OrbState(state, reachable: reachable) }
    public var timeline: [HarnessEvent] { events.filter { $0.timelineText != nil } }

    public func start() {
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let s = try await self.client.state(since: self.state?.revision ?? -1, wait: 25)
                    if s.revision != self.state?.revision {
                        let new = try await self.client.events(after: self.events.last?.seq ?? max(0, s.revision - 300))
                        self.events.append(contentsOf: new)
                        if self.events.count > 1000 { self.events.removeFirst(self.events.count - 1000) }
                        self.state = s
                    }
                    self.reachable = true; self.lastError = nil
                } catch {
                    self.reachable = false; self.lastError = "\(error)"
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        }
    }

    public func stop() { task?.cancel() }

    /// The only write a monitor can make.
    public func decide(_ a: ToolCallRecord, approve: Bool) async {
        deciding.insert(a.id); defer { deciding.remove(a.id) }
        do { try await client.decide(approvalID: a.id, approve: approve) } catch { lastError = "\(error)" }
    }
}
