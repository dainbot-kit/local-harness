// iPhone/iPad monitor. In Xcode: File > New > Project > iOS App ("Local Harness Monitor", SwiftUI),
// File > Add Package Dependencies > Add Local… > select LocalHarnessApp, add the "MonitorUI" library to the app target,
// replace the generated App file with this one. Viewing from away needs `tailscale serve` on the Mac (see README).
import SwiftUI
import HarnessCore
import MonitorUI

@main
struct LocalHarnessMonitorApp: App {
    @AppStorage("serverURL") private var url = "https://your-mac.your-tailnet.ts.net"
    @State private var token = TokenKeychain.load() ?? ""
    @State private var model: MonitorModel?
    var body: some Scene {
        WindowGroup {
            NavigationStack {
                if let model { MonitorRootView(model: model).toolbar { Button("Server") { self.model = nil } } }
                else {
                    ConnectionSettings(url: $url, token: $token)
                        .toolbar { Button("Connect") { TokenKeychain.save(token); if let u = URL(string: url) { model = MonitorModel(client: StateClient(base: u, token: token)) } } }
                        .navigationTitle("Local Harness")
                }
            }
            .onAppear { if model == nil, !token.isEmpty, let u = URL(string: url) { model = MonitorModel(client: StateClient(base: u, token: token)) } }
        }
    }
}
