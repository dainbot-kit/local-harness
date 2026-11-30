#if canImport(SwiftUI) && os(macOS)
import SwiftUI
import AppKit
import HarnessCore
import MonitorUI

/// macOS monitor. Reads the token from ~/LocalHarness/.api_token so approve/deny works without setup.
@main
struct LocalHarnessApp: App {
    let model: MonitorModel
    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        let home = ConfigLoader.harnessHome()
        let cfg = try? ConfigLoader.load(home: home)
        let token = (try? String(contentsOf: home.appendingPathComponent(".api_token"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        model = MonitorModel(client: StateClient(base: cfg?.backendURL ?? URL(string: "http://127.0.0.1:8767")!, token: token))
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
