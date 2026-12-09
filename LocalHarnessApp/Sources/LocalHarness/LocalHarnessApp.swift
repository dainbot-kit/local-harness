#if canImport(SwiftUI) && os(macOS)
import SwiftUI
import AppKit
import HarnessCore
import MonitorUI

/// First-run bootstrap for the DMG build. If ~/LocalHarness has no harness.config.json, the bundled harness
/// (Contents/Resources/harness) is copied there. Existing files are never overwritten. If the backend API on
/// 127.0.0.1:8767 is not answering, `app.py serve` is started with the best local Python, and stopped on quit.
/// Nothing here binds a port itself; the http-api adapter refuses non-loopback binds.
enum Bootstrap {
    nonisolated(unsafe) static var backend: Process?

    static func log(_ home: URL, _ msg: String) {
        let dir = home.appendingPathComponent("logs"); try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appendingPathComponent("app-bootstrap.log"); let line = "\(Date()) \(msg)\n"
        if let h = try? FileHandle(forWritingTo: f) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: f, atomically: true, encoding: .utf8) }
    }

    static func installPayload(home: URL) {
        let fm = FileManager.default
        guard let payload = Bundle.main.resourceURL?.appendingPathComponent("harness"), fm.fileExists(atPath: payload.path) else { return }
        try? fm.createDirectory(at: home, withIntermediateDirectories: true)
        guard let items = fm.enumerator(at: payload, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        var copied = 0
        for case let src as URL in items {
            let rel = String(src.path.dropFirst(payload.path.count + 1))
            let dst = home.appendingPathComponent(rel)
            let isDir = (try? src.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir { try? fm.createDirectory(at: dst, withIntermediateDirectories: true); continue }
            if fm.fileExists(atPath: dst.path) { continue }   // never overwrite the user's files
            if (try? fm.copyItem(at: src, to: dst)) != nil { copied += 1 }
        }
        for d in ["requests/inbox", "requests/ingested", "data", "logs"] { try? fm.createDirectory(at: home.appendingPathComponent(d), withIntermediateDirectories: true) }
        if !fm.fileExists(atPath: home.appendingPathComponent(".env").path) {
            fm.createFile(atPath: home.appendingPathComponent(".env").path, contents: Data(), attributes: [.posixPermissions: 0o600])
        }
        if copied > 0 { log(home, "installed \(copied) harness files into \(home.path)") }
    }

    static func backendUp(_ url: URL) -> Bool {
        let sem = DispatchSemaphore(value: 0); nonisolated(unsafe) var ok = false
        var req = URLRequest(url: url.appendingPathComponent("api/state")); req.timeoutInterval = 1.5
        URLSession.shared.dataTask(with: req) { _, resp, _ in ok = (resp as? HTTPURLResponse) != nil; sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 2); return ok
    }

    static func python(home: URL) -> String? {
        let fm = FileManager.default
        for p in [home.appendingPathComponent(".venv/bin/python").path, "/opt/homebrew/bin/python3.12", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"] where fm.isExecutableFile(atPath: p) { return p }
        // /usr/bin/python3 is a stub that pops an install dialog unless the Command Line Tools exist.
        let xs = Process(); xs.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select"); xs.arguments = ["-p"]
        xs.standardOutput = FileHandle.nullDevice; xs.standardError = FileHandle.nullDevice
        if (try? xs.run()) != nil { xs.waitUntilExit(); if xs.terminationStatus == 0 { return "/usr/bin/python3" } }
        return nil
    }

    static func startBackend(home: URL, url: URL) {
        if backendUp(url) { log(home, "backend already running at \(url)"); return }
        guard fm(home.appendingPathComponent("app.py")) else { log(home, "no app.py in \(home.path); backend not started"); return }
        guard let py = python(home: home) else { log(home, "no Python 3 found (install Homebrew python@3.12 or Xcode Command Line Tools); backend not started"); return }
        let p = Process(); p.executableURL = URL(fileURLWithPath: py); p.arguments = [home.appendingPathComponent("app.py").path, "serve"]
        p.currentDirectoryURL = home
        var env = ProcessInfo.processInfo.environment; env["HARNESS_HOME"] = home.path
        env["PATH"] = "\(home.path)/.venv/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"; p.environment = env
        let logURL = home.appendingPathComponent("logs/harness.log")
        if !FileManager.default.fileExists(atPath: logURL.path) { FileManager.default.createFile(atPath: logURL.path, contents: nil) }
        if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); p.standardOutput = h; p.standardError = h }
        do { try p.run(); backend = p; log(home, "started backend pid \(p.processIdentifier) with \(py)") }
        catch { log(home, "backend start failed: \(error)") }
        if !py.hasPrefix(home.path) { makeVenv(home: home, py: py) }
    }

    /// One-time: ~/LocalHarness/.venv with requirements.txt (mcp, watchdog) so MCP adapters work from the next launch.
    static func makeVenv(home: URL, py: String) {
        let venv = home.appendingPathComponent(".venv").path
        guard !fm(URL(fileURLWithPath: venv)), fm(home.appendingPathComponent("requirements.txt")) else { return }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "'\(py)' -m venv '\(venv)' && '\(venv)/bin/pip' install -q -r '\(home.path)/requirements.txt'"]
        p.currentDirectoryURL = home
        if let h = try? FileHandle(forWritingTo: home.appendingPathComponent("logs/harness.log")) { h.seekToEndOfFile(); p.standardOutput = h; p.standardError = h }
        do { try p.run(); log(home, "creating .venv in background (pid \(p.processIdentifier))") } catch { log(home, "venv start failed: \(error)") }
    }

    static func fm(_ u: URL) -> Bool { FileManager.default.fileExists(atPath: u.path) }

    static func readToken(_ home: URL) -> String? {
        (try? String(contentsOf: home.appendingPathComponent(".api_token"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) { Bootstrap.backend?.terminate() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// macOS monitor. Reads the token from ~/LocalHarness/.api_token so approve/deny works without setup.
@main
struct LocalHarnessApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    let model: MonitorModel
    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        let home = ConfigLoader.harnessHome()
        Bootstrap.installPayload(home: home)
        let cfg = try? ConfigLoader.load(home: home)
        let url = cfg?.backendURL ?? URL(string: "http://127.0.0.1:8767")!
        Bootstrap.startBackend(home: home, url: url)
        let m = MonitorModel(client: StateClient(base: url, token: Bootstrap.readToken(home)))
        model = m
        if m.client.token == nil {   // a freshly started backend writes the token a moment later
            Task { @MainActor in
                for _ in 0..<40 { try? await Task.sleep(for: .milliseconds(500)); if let t = Bootstrap.readToken(home) { m.client.token = t; break } }
            }
        }
    }
    var body: some Scene {
        WindowGroup("Local Harness") { MonitorRootView(model: model).frame(minWidth: 420, minHeight: 640) }
            .windowStyle(.hiddenTitleBar)
    }
}
#else
@main
struct LocalHarnessStub {
    static func main() { print("Local Harness monitor UI requires macOS 15+ (iPhone/iPad: see ios/LocalHarnessMonitorApp.swift). Use harness-cli here.") }
}
#endif
