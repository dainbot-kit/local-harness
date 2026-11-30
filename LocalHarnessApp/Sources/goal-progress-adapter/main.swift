import Foundation
import HarnessCore

/// EXAMPLE adapter (kind: exec, written in Swift): rolls request statuses up per goal into state.goals_progress.
struct GoalProgress: Adapter {
    let id = "goal-progress"
    let subscribes = ["core.started", "requests.*.status", "goals"]

    func react(change: StateChange, state: JSONValue) async -> [StateMutation] {
        guard case .object(let requests)? = state["requests"], let goals = state["goals"]?.array else { return [] }
        var progress: [String: JSONValue] = [:]
        for g in goals {
            guard let gid = g["id"]?.string else { continue }
            var counts: [String: Double] = [:]
            for (_, r) in requests where r["goal_id"]?.string == gid { counts[r["status"]?.string ?? "?", default: 0] += 1 }
            let total = counts.values.reduce(0, +), done = counts["DONE"] ?? 0
            progress[gid] = .object(["name": g["name"] ?? .null, "total": .number(total), "done": .number(done),
                                     "by_status": .object(counts.mapValues { .number($0) }), "percent": .number(total > 0 ? (done / total * 100).rounded() : 0)])
        }
        let new = JSONValue.object(progress)
        return state["goals_progress"] == new ? [] : [StateMutation(.set, "goals_progress", new, event: "goals.progress")]
    }
}

await ExecAdapterHost.run(GoalProgress())
