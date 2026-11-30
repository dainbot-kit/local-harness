import Foundation
import HarnessCore

// mac-operator: exec adapter that operates the Mac for tool_calls on server "mac".
// Order of methods per operation: Accessibility (AXUIElement) -> AppleScript/JXA -> Shortcuts CLI -> ScreenCaptureKit + Vision OCR + CGEvent.
// Every attempt is recorded in tool_calls.<id>.attempts and the winning method in tool_calls.<id>.method_used (and the event log).
// Risky actions are never executed without status "approved" in state (defence in depth on top of the agent's approval rule).

struct OpRequest { var action: String; var app: String?; var role: String?; var title: String?; var identifier: String?; var value: String?; var shortcut: String? }
struct Attempt { var method: String; var ok: Bool; var detail: String
    var json: JSONValue { .object(["method": .string(method), "ok": .bool(ok), "detail": .string(String(detail.prefix(600)))]) } }

let readOnlyActions: Set<String> = ["read_ui", "find", "ocr_find"]
let catalog: [(String, String)] = [
    ("read_ui", "Read the accessibility tree of an app (role/title/value), optionally filtered by role/title. Read-only."),
    ("press", "Press a button/menu item found by role+title in an app. Risky: needs approval."),
    ("set_value", "Set the value of a field found by role+title (or identifier). Risky: needs approval."),
    ("type", "Type text into the focused element of an app. Risky: needs approval."),
    ("open_app", "Open/activate an app by name. Risky: needs approval."),
    ("run_shortcut", "Run a named Shortcut (shortcuts run). Risky: needs approval."),
]

func schema(_ action: String) -> JSONValue {
    var props: [String: JSONValue] = ["app": .object(["type": .string("string"), "description": .string("App name, e.g. Finder")])]
    for k in ["role", "title", "identifier"] { props[k] = .object(["type": .string("string")]) }
    if ["set_value", "type"].contains(action) { props["value"] = .object(["type": .string("string")]) }
    if action == "run_shortcut" { props = ["shortcut": .object(["type": .string("string")]), "value": .object(["type": .string("string"), "description": .string("optional text input")])] }
    return .object(["type": .string("object"), "properties": .object(props)])
}

// MARK: - methods (macOS only; on Linux every method reports "unavailable")
#if os(macOS)
import AppKit
import ApplicationServices
import ScreenCaptureKit
import Vision

enum AX {
    static func appElement(_ name: String?) -> (AXUIElement, NSRunningApplication)? {
        guard let name else { return nil }
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == name || $0.bundleIdentifier == name }) else { return nil }
        return (AXUIElementCreateApplication(app.processIdentifier), app)
    }
    static func attr(_ e: AXUIElement, _ a: String) -> String? {
        var v: CFTypeRef?; guard AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success else { return nil }
        return v.map { "\($0)" }
    }
    static func children(_ e: AXUIElement) -> [AXUIElement] {
        var v: CFTypeRef?; guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &v) == .success else { return [] }
        return (v as? [AXUIElement]) ?? []
    }
    static func find(_ root: AXUIElement, _ op: OpRequest, limit: Int = 4000) -> AXUIElement? {
        var queue = [root], seen = 0
        while !queue.isEmpty && seen < limit {
            let e = queue.removeFirst(); seen += 1
            let roleOK = op.role.map { attr(e, kAXRoleAttribute) == $0 } ?? true
            let titleOK = op.title.map { t in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains { attr(e, $0)?.localizedCaseInsensitiveContains(t) == true } } ?? true
            let idOK = op.identifier.map { attr(e, kAXIdentifierAttribute) == $0 } ?? true
            if roleOK && titleOK && idOK && (op.role != nil || op.title != nil || op.identifier != nil) { return e }
            queue.append(contentsOf: children(e))
        }
        return nil
    }
    static func dump(_ root: AXUIElement, _ op: OpRequest, max: Int = 200) -> String {
        var out: [String] = [], queue: [(AXUIElement, Int)] = [(root, 0)]
        while let (e, d) = queue.first, out.count < max {
            queue.removeFirst()
            let role = attr(e, kAXRoleAttribute) ?? "?", title = attr(e, kAXTitleAttribute) ?? attr(e, kAXDescriptionAttribute) ?? ""
            if (op.role.map { $0 == role } ?? true) && (op.title.map { title.localizedCaseInsensitiveContains($0) } ?? true) {
                out.append(String(repeating: "  ", count: min(d, 8)) + "\(role) \"\(title)\"" + (attr(e, kAXValueAttribute).map { " = \($0.prefix(80))" } ?? ""))
            }
            if d < 12 { queue.append(contentsOf: children(e).map { ($0, d + 1) }) }
        }
        return out.joined(separator: "\n")
    }
    static func run(_ op: OpRequest) -> Attempt {
        guard AXIsProcessTrusted() else { return Attempt(method: "accessibility", ok: false, detail: "Accessibility permission not granted to Local Harness Operator") }
        if op.action == "open_app" { return Attempt(method: "accessibility", ok: false, detail: "not an AX operation") }
        guard let (root, app) = appElement(op.app) else { return Attempt(method: "accessibility", ok: false, detail: "app not running: \(op.app ?? "nil")") }
        switch op.action {
        case "read_ui", "find": return Attempt(method: "accessibility", ok: true, detail: dump(root, op))
        case "type":
            app.activate()
            var focused: CFTypeRef?
            guard AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &focused) == .success, let f = focused else { return Attempt(method: "accessibility", ok: false, detail: "no focused element") }
            let r = AXUIElementSetAttributeValue(f as! AXUIElement, kAXValueAttribute as CFString, (op.value ?? "") as CFString)
            return Attempt(method: "accessibility", ok: r == .success, detail: "set focused value: \(r.rawValue)")
        default:
            guard let e = find(root, op) else { return Attempt(method: "accessibility", ok: false, detail: "element not found by role/title/identifier") }
            let r = op.action == "press" ? AXUIElementPerformAction(e, kAXPressAction as CFString)
                                         : AXUIElementSetAttributeValue(e, kAXValueAttribute as CFString, (op.value ?? "") as CFString)
            return Attempt(method: "accessibility", ok: r == .success, detail: "\(op.action) -> AXError \(r.rawValue)")
        }
    }
}

enum Script {
    static func esc(_ s: String?) -> String { (s ?? "").replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
    static func run(_ op: OpRequest) -> Attempt {
        let app = esc(op.app), title = esc(op.title), value = esc(op.value)
        let src: String
        switch op.action {
        case "open_app": src = "tell application \"\(app)\" to activate"
        case "press": src = "tell application \"System Events\" to tell process \"\(app)\" to click (first UI element of entire contents of window 1 whose name is \"\(title)\")"
        case "set_value": src = "tell application \"System Events\" to tell process \"\(app)\" to set value of (first UI element of entire contents of window 1 whose name is \"\(title)\") to \"\(value)\""
        case "type": src = "tell application \"\(app)\" to activate\ntell application \"System Events\" to keystroke \"\(value)\""
        case "read_ui", "find": src = "tell application \"System Events\" to tell process \"\(app)\" to get {role, name} of entire contents of window 1"
        default: return Attempt(method: "applescript", ok: false, detail: "no script for \(op.action)")
        }
        var err: NSDictionary?
        let out = NSAppleScript(source: src)?.executeAndReturnError(&err)
        if let err { return Attempt(method: "applescript", ok: false, detail: "\(err[NSAppleScript.errorMessage] ?? err)") }
        return Attempt(method: "applescript", ok: true, detail: out?.stringValue ?? "ok")
    }
}

enum Shortcuts {
    static func run(_ op: OpRequest, map: [String: String]) -> Attempt {
        guard let name = op.action == "run_shortcut" ? op.shortcut : map[op.action] else { return Attempt(method: "shortcuts", ok: false, detail: "no Shortcut configured for \(op.action)") }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        var args = ["run", name]
        let input = FileManager.default.temporaryDirectory.appendingPathComponent("lh-shortcut-\(UUID().uuidString).json")
        let payload = JSONValue.object(["app": .string(op.app ?? ""), "title": .string(op.title ?? ""), "value": .string(op.value ?? "")]).compact
        if (try? payload.write(to: input, atomically: true, encoding: .utf8)) != nil { args += ["--input-path", input.path] }
        let out = Pipe(); p.arguments = args; p.standardOutput = out; p.standardError = out
        do { try p.run(); p.waitUntilExit() } catch { return Attempt(method: "shortcuts", ok: false, detail: "\(error)") }
        try? FileManager.default.removeItem(at: input)
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return Attempt(method: "shortcuts", ok: p.terminationStatus == 0, detail: "shortcuts run \(name): exit \(p.terminationStatus) \(text)")
    }
}

enum OCR {
    static func screenshot() async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { throw NSError(domain: "ocr", code: 1, userInfo: [NSLocalizedDescriptionKey: "no display"]) }
        let cfg = SCStreamConfiguration(); cfg.width = display.width * 2; cfg.height = display.height * 2
        return try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg)
    }
    static func locate(_ text: String, in image: CGImage) throws -> CGRect? {
        let req = VNRecognizeTextRequest(); req.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: image).perform([req])
        let hit = (req.results ?? []).first { $0.topCandidates(1).first?.string.localizedCaseInsensitiveContains(text) == true }
        return hit?.boundingBox
    }
    static func click(at p: CGPoint) {
        for t in [CGEventType.leftMouseDown, .leftMouseUp] { CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap) }
    }
    static func type(_ s: String) {
        for ch in s.utf16 { for down in [true, false] { let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down); var c = ch; e?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &c); e?.post(tap: .cghidEventTap) } }
    }
    static func run(_ op: OpRequest) async -> Attempt {
        guard let target = op.title, !target.isEmpty else { return Attempt(method: "ocr_cgevent", ok: false, detail: "needs a visible title to look for") }
        do {
            if let a = op.app { NSWorkspace.shared.runningApplications.first { $0.localizedName == a }?.activate() }
            let img = try await screenshot()
            guard let box = try locate(target, in: img) else { return Attempt(method: "ocr_cgevent", ok: false, detail: "text '\(target)' not found on screen") }
            let screen = NSScreen.main?.frame ?? .zero   // Vision: normalized, origin bottom-left; CGEvent: points, origin top-left
            let p = CGPoint(x: (box.midX) * screen.width, y: (1 - box.midY) * screen.height)
            if readOnlyActions.contains(op.action) { return Attempt(method: "ocr_cgevent", ok: true, detail: "found '\(target)' at \(Int(p.x)),\(Int(p.y))") }
            click(at: p)
            if ["set_value", "type"].contains(op.action) { type(op.value ?? "") }
            return Attempt(method: "ocr_cgevent", ok: true, detail: "clicked '\(target)' at \(Int(p.x)),\(Int(p.y))" + (op.value.map { " and typed \($0.count) chars" } ?? ""))
        } catch { return Attempt(method: "ocr_cgevent", ok: false, detail: "\(error)") }
    }
}

func perform(_ op: OpRequest, methods: [String], shortcutMap: [String: String]) async -> [Attempt] {
    var attempts: [Attempt] = []
    for m in methods {
        let a: Attempt
        switch m {
        case "accessibility": a = await MainActor.run { AX.run(op) }
        case "applescript": a = await MainActor.run { Script.run(op) }
        case "shortcuts": a = Shortcuts.run(op, map: shortcutMap)
        case "ocr_cgevent": a = await OCR.run(op)
        default: a = Attempt(method: m, ok: false, detail: "unknown method")
        }
        attempts.append(a)
        if a.ok { break }
    }
    return attempts
}
#else
func perform(_ op: OpRequest, methods: [String], shortcutMap: [String: String]) async -> [Attempt] {
    methods.map { Attempt(method: $0, ok: false, detail: "unavailable: macOS-only (AXUIElement/AppleScript/Shortcuts/ScreenCaptureKit)") }
}
#endif

// MARK: - adapter
struct MacOperator: Adapter {
    let id = "mac-operator"
    let subscribes = ["core.started", "tool_calls.*.status"]
    let cfg = ExecAdapterHost.config

    func react(change: StateChange, state: JSONValue) async -> [StateMutation] {
        var muts: [StateMutation] = []
        let enabled = cfg["enabled_actions"]?.array?.compactMap(\.string) ?? catalog.map(\.0)
        if change.keys.contains("core.started") {
            let tools: [JSONValue] = catalog.filter { enabled.contains($0.0) }.map { .object(["name": .string($0.0), "description": .string($0.1), "input_schema": schema($0.0)]) }
            #if os(macOS)
            let status = "ok"
            #else
            let status = "error"
            #endif
            muts.append(StateMutation(.set, "mcp.mac", .object(["enabled": .bool(true), "status": .string(status), "tools": .array(catalog.filter { enabled.contains($0.0) }.map { .string($0.0) }),
                                                                 "tool_schemas": .array(tools), "adapter": .string(id), "error": status == "ok" ? .null : .string("mac-operator only runs on macOS")]), event: "mcp.status"))
        }
        guard case .object(let calls)? = state["tool_calls"] else { return muts }
        let methods = cfg["methods"]?.array?.compactMap(\.string) ?? ["accessibility", "applescript", "shortcuts", "ocr_cgevent"]
        let shortcutMap = (cfg["shortcut_fallbacks"].flatMap { try? $0.to([String: String].self) }) ?? [:]
        for (tid, tc) in calls where tc["server"]?.string == "mac" {
            let status = tc["status"]?.string ?? "", action = tc["tool"]?.string ?? ""
            guard status == "queued" || status == "approved" else { continue }
            if !enabled.contains(action) {
                muts.append(StateMutation(.merge, "tool_calls.\(tid)", .object(["status": .string("failed"), "result": .string("action '\(action)' is not enabled in mac-operator manifest")]), event: "tool.failed")); continue
            }
            if !readOnlyActions.contains(action) && status != "approved" {   // risky without an approval in state: hold it
                muts.append(StateMutation(.merge, "tool_calls.\(tid)", .object(["status": .string("needs_approval"), "reason": .string("mac-operator: '\(action)' changes the Mac and needs your approval")]),
                                          event: "approval.requested", data: .object(["request_id": tc["request_id"] ?? .null, "tool": .string("mac__\(action)"), "arguments": tc["arguments"] ?? .null])))
                continue
            }
            let a = tc["arguments"] ?? .object([:])
            let op = OpRequest(action: action, app: a["app"]?.string, role: a["role"]?.string, title: a["title"]?.string, identifier: a["identifier"]?.string, value: a["value"]?.string, shortcut: a["shortcut"]?.string)
            let attempts = await perform(op, methods: action == "run_shortcut" ? ["shortcuts"] : methods, shortcutMap: shortcutMap)
            let win = attempts.first { $0.ok }
            muts.append(StateMutation(.merge, "tool_calls.\(tid)", .object([
                "status": .string(win == nil ? "failed" : "done"), "method_used": win.map { .string($0.method) } ?? .null,
                "attempts": .array(attempts.map(\.json)), "result": .string(win?.detail ?? attempts.map { "\($0.method): \($0.detail)" }.joined(separator: " | ")),
                "finished_at": .string(ISO8601DateFormatter().string(from: Date()))]),
                event: win == nil ? "tool.failed" : "tool.done",
                data: .object(["request_id": tc["request_id"] ?? .null, "tool": .string("mac__\(action)"), "method_used": win.map { .string($0.method) } ?? .null,
                               "result": .string(String((win?.detail ?? "all methods failed").prefix(200)))])))
        }
        return muts
    }
}

await ExecAdapterHost.run(MacOperator())
