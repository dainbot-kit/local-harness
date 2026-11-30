import Foundation

/// A state change delivered by the core: which subscribed keys changed, at which revision, from which events.
public struct StateChange: Codable, Sendable { public var keys: [String]; public var revision: Int; public var events: [String]? }

/// A write request. The core checks `path` against the manifest's `writes` globs, applies the batch atomically and logs one event.
public struct StateMutation: Codable, Sendable {
    public enum Op: String, Codable, Sendable { case set, merge, append, delete }
    public var op: Op; public var path: String; public var value: JSONValue?; public var event: String?; public var data: JSONValue?
    public init(_ op: Op, _ path: String, _ value: JSONValue? = nil, event: String? = nil, data: JSONValue? = nil) {
        self.op = op; self.path = path; self.value = value; self.event = event; self.data = data
    }
}

/// The one protocol every Local Harness extension implements. The core stays closed; capabilities are adapters.
public protocol Adapter: Sendable {
    var id: String { get }
    /// State-key globs (e.g. "requests.*.status") plus the synthetic keys "core.started" and "tick".
    var subscribes: [String] { get }
    func react(change: StateChange, state: JSONValue) async -> [StateMutation]
}

/// Hosts a Swift adapter as a `kind: exec` process: one JSON line in per change, one JSON line out.
public enum ExecAdapterHost {
    struct Input: Decodable { var change: StateChange; var state: JSONValue }
    struct Output: Encodable { var mutations: [StateMutation] }

    public static func run(_ adapter: some Adapter) async {
        let enc = JSONEncoder()
        while let line = readLine(strippingNewline: true) {
            var muts: [StateMutation] = []
            if let input = try? JSONDecoder().decode(Input.self, from: Data(line.utf8)) {
                muts = await adapter.react(change: input.change, state: input.state)
            }
            let out = (try? enc.encode(Output(mutations: muts))).map { String(decoding: $0, as: UTF8.self) } ?? #"{"mutations":[]}"#
            FileHandle.standardOutput.write(Data((out + "\n").utf8))
        }
    }

    /// Manifest `config`, passed by the core in ADAPTER_CONFIG.
    public static var config: JSONValue { ProcessInfo.processInfo.environment["ADAPTER_CONFIG"].flatMap(JSONValue.parse) ?? .object([:]) }
}
