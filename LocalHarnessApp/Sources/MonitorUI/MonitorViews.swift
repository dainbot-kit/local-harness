#if canImport(SwiftUI)
import SwiftUI
import HarnessCore

/// Siri-style glowing orb: colour = state, motion = activity.
public struct StatusOrb: View {
    var state: OrbState
    @State private var spin = false
    @State private var pulse = false
    public init(state: OrbState) { self.state = state }
    var colors: [Color] {
        switch state {
        case .idle: [.blue, .purple, .cyan, .blue]
        case .working: [.cyan, .purple, .pink, .blue, .cyan]
        case .waiting: [.orange, .yellow, .pink, .orange]
        case .error: [.red, .pink, .orange, .red]
        case .offline: [.gray, .gray.opacity(0.5), .gray]
        }
    }
    public var body: some View {
        ZStack {
            Circle().fill(AngularGradient(colors: colors, center: .center)).blur(radius: 28).opacity(0.85)
                .scaleEffect(pulse ? 1.15 : 0.95)
            Circle().fill(AngularGradient(colors: colors, center: .center)).blur(radius: 6)
                .rotationEffect(.degrees(spin ? 360 : 0)).scaleEffect(0.78)
            Circle().fill(.ultraThinMaterial).scaleEffect(0.62).blendMode(.overlay)
        }
        .frame(width: 140, height: 140)
        .onAppear { animate() }
        .onChange(of: state) { _, _ in animate() }
        .accessibilityLabel("Agent \(state.rawValue)")
    }
    func animate() {
        let speed: Double = state == .working ? 2.5 : (state == .offline ? 0 : 9)
        if speed > 0 { withAnimation(.linear(duration: speed).repeatForever(autoreverses: false)) { spin = true } } else { spin = false }
        withAnimation(.easeInOut(duration: state == .waiting ? 0.8 : 2.2).repeatForever(autoreverses: true)) { pulse = state != .offline }
    }
}

/// Grok-Bot-style approval card: the only action in the app.
public struct ApprovalCard: View {
    let approval: ToolCallRecord
    let busy: Bool
    let decide: (Bool) -> Void
    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Needs your approval", systemImage: "hand.raised.fill").font(.headline).foregroundStyle(.orange)
            Text(approval.qualifiedName).font(.system(.body, design: .monospaced))
            Text(approval.arguments?.compact ?? "{}").font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(4)
            if let r = approval.reason { Text(r).font(.callout) }
            HStack {
                Button(role: .destructive) { decide(false) } label: { Text("Deny").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
                Button { decide(true) } label: { Text("Approve").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
            }.disabled(busy).controlSize(.large)
        }
        .padding(16).background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(.orange.opacity(0.4)))
    }
}

/// Numbered tool-use steps of one task, updated live from state.steps.
public struct StepTimeline: View {
    let steps: [Step]
    let title: String
    public init(steps: [Step], title: String) { self.steps = steps; self.title = title }
    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.subheadline.weight(.semibold)).lineLimit(2).padding(.bottom, 8)
            ForEach(steps) { s in
                HStack(alignment: .top, spacing: 10) {
                    ZStack {
                        Circle().fill(color(s).opacity(0.18)).frame(width: 26, height: 26)
                        if s.status == "running" { ProgressView().controlSize(.mini) }
                        else { Text("\(s.seq)").font(.caption.monospacedDigit().bold()).foregroundStyle(color(s)) }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(s.action).font(.callout.monospaced())
                            Image(systemName: icon(s)).foregroundStyle(color(s)).font(.caption)
                            Spacer(minLength: 0)
                            if let d = s.durationText { Text(d).font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
                        }
                        Text([s.adapter, s.method].compactMap { $0 }.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary)
                        if let sum = s.summary, !sum.isEmpty { Text(sum).font(.caption).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled) }
                    }
                }
                .padding(.vertical, 5)
                .animation(.easeInOut, value: s.status)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
    }
    func color(_ s: Step) -> Color { switch s.status { case "done": .green; case "failed": .red; case "running": .blue; default: .orange } }
    func icon(_ s: Step) -> String { switch s.status { case "done": "checkmark.circle.fill"; case "failed": "xmark.octagon.fill"; case "running": "circle.dotted"; default: "clock" } }
}

struct TimelineRow: View {
    let event: HarnessEvent
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(color).frame(width: 8, height: 8).padding(.top, 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(event.timelineText ?? event.type).font(.callout).textSelection(.enabled)
                Text("\(String(event.ts.dropFirst(11).prefix(8))) · \(event.actor)").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(10).background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
    }
    var color: Color {
        if event.type.hasPrefix("approval") { return .orange }
        if event.type.contains("error") || event.type == "report" || event.type.hasSuffix("failed") { return .red }
        if event.type == "request.finished" || event.type == "tool.done" { return .green }
        return .blue
    }
}

/// One screen: orb + headline, pending approval cards, one ongoing thread. Read-mostly.
public struct MonitorRootView: View {
    @State var model: MonitorModel
    @State private var showDetails = false
    public init(model: MonitorModel) { _model = State(initialValue: model) }
    public var body: some View {
        VStack(spacing: 0) {
            // Pinned header: the orb, headline and approval cards stay visible while the activity feed scrolls underneath.
            VStack(spacing: 10) {
                StatusOrb(state: model.orb).scaleEffect(0.78).frame(width: 112, height: 112).padding(.top, 14)
                Text(model.reachable ? (model.state?.agent?.headline ?? "…") : "Can't reach Local Harness").font(.title3.weight(.medium)).multilineTextAlignment(.center).lineLimit(2)
                    .animation(.easeInOut(duration: 0.35), value: model.state?.agent?.headline)
                chips
                ForEach(model.state?.pendingApprovals ?? []) { a in
                    ApprovalCard(approval: a, busy: model.deciding.contains(a.id)) { ok in Task { await model.decide(a, approve: ok) } }
                        .transition(.scale(scale: 0.92).combined(with: .opacity))
                }
            }
            .padding(.horizontal).padding(.bottom, 8)
            .animation(.spring(duration: 0.45), value: model.state?.pendingApprovals.count ?? 0)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 16) {
                        if let st = model.state, let rid = st.focusRequestID, let steps = st.steps?[rid] {
                            StepTimeline(steps: steps, title: "\(st.requests?[rid]?.goal ?? rid) · \(st.requests?[rid]?.status ?? "")")
                        }
                        LazyVStack(spacing: 8) { ForEach(model.timeline) { TimelineRow(event: $0).id($0.seq) } }
                        if let e = model.lastError, !model.reachable { Text(e).font(.caption2).foregroundStyle(.secondary) }
                    }.padding()
                }
                .onChange(of: model.events.last?.seq) { _, s in if let s { withAnimation { proxy.scrollTo(s, anchor: .bottom) } } }
            }
        }
        .toolbar { Button { showDetails = true } label: { Image(systemName: "list.bullet.rectangle") } }
        .sheet(isPresented: $showDetails) { DetailsView(state: model.state).frame(minWidth: 420, minHeight: 480) }
        .task { model.start() }
    }
    var chips: some View {
        HStack(spacing: 8) {
            chip("cpu", model.state?.modelName ?? "model ?")
            chip("wrench.and.screwdriver", "MCP \((model.state?.mcp ?? [:]).values.filter { $0.status == "ok" }.count)/\((model.state?.mcp ?? [:]).values.filter { $0.enabled ?? true }.count)")
            chip("puzzlepiece.extension", "\((model.state?.adapters ?? [:]).values.filter { $0.status == "loaded" }.count) adapters")
            chip("doc.text.magnifyingglass", "\(model.state?.index?.files_total ?? 0) files")
            chip("number", "rev \(model.state?.revision ?? 0)")
        }.font(.caption)
    }
    func chip(_ icon: String, _ text: String) -> some View {
        Label(text, systemImage: icon).padding(.horizontal, 10).padding(.vertical, 5).background(.thinMaterial, in: Capsule())
    }
}

/// Read-only drill-down: requests (VerifiedAction), goals, MCP and index status straight from state.
struct DetailsView: View {
    let state: HarnessState?
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section("Requests") {
                    ForEach(state?.sortedRequests ?? []) { r in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack { Text(r.status).bold().foregroundStyle(r.status == "DONE" ? .green : r.status == "FAILED" ? .red : r.status == "BLOCKED" ? .orange : .blue); Text(r.id).foregroundStyle(.secondary) }
                            Text(r.goal)
                            if let n = r.next_action { Text("Next: \(n)").font(.caption) }
                            Text("\(r.evidence.count) evidence · attempt \(r.attempts) · \(state?.steps?[r.id]?.count ?? 0) steps").font(.caption2).foregroundStyle(.secondary)
                            if let steps = state?.steps?[r.id], !steps.isEmpty {
                                DisclosureGroup("Steps") { StepTimeline(steps: steps, title: r.id) }.font(.caption)
                            }
                        }
                    }
                }
                Section("Goals") {
                    ForEach(state?.goals ?? []) { g in
                        VStack(alignment: .leading) {
                            Text(g.name).bold(); Text(g.goal).font(.caption)
                            if let p = state?.goals_progress?[g.id] { ProgressView(value: p.percent, total: 100) { Text("\(Int(p.done))/\(Int(p.total)) done").font(.caption2) } }
                        }
                    }
                }
                Section("Recent tool calls") {
                    ForEach((state?.tool_calls ?? [:]).values.sorted { ($0.requested_at ?? "") > ($1.requested_at ?? "") }.prefix(20)) { t in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack { Text(t.qualifiedName).font(.callout.monospaced()); Spacer(); Text(t.status).font(.caption) }
                            if let m = t.method_used { Text("via \(m)").font(.caption2).foregroundStyle(.secondary) }
                        }
                    }
                }
                Section("Sandboxes") {
                    ForEach((state?.sandboxes ?? [:]).values.sorted { $0.id > $1.id }.prefix(10)) { b in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack { Text(b.id).font(.caption.monospaced()); Spacer(); Text("\(b.engine) · exit \(b.exit_code.map(String.init) ?? "…")").font(.caption) }
                            Text("\(b.diff?.files_changed ?? 0) files changed · \(b.promotion?.status ?? "none")").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Adapters") {
                    ForEach((state?.adapters ?? [:]).sorted { $0.key < $1.key }, id: \.key) { k, v in
                        LabeledContent(k, value: v.error.map { "error: \($0.prefix(60))" } ?? "\(v.status) · \(v.kind ?? "")")
                    }
                }
                Section("MCP servers") {
                    ForEach((state?.mcp ?? [:]).sorted { $0.key < $1.key }, id: \.key) { k, v in
                        LabeledContent(k, value: (v.enabled ?? true) ? "\(v.status) · \((v.tools ?? []).count) tools" : "off")
                    }
                }
                Section("File index") {
                    LabeledContent("Status", value: state?.index?.status ?? "?")
                    LabeledContent("Files", value: "\(state?.index?.files_total ?? 0)")
                    LabeledContent("Embeddings", value: (state?.index?.embeddings ?? false) ? "local" : "keyword only")
                }
            }
            .navigationTitle("State")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

/// iPhone/iPad connection settings (URL + token kept in the Keychain).
public struct ConnectionSettings: View {
    @Binding var url: String
    @Binding var token: String
    public init(url: Binding<String>, token: Binding<String>) { _url = url; _token = token }
    public var body: some View {
        Form {
            TextField("https://your-mac.tailnet.ts.net", text: $url)
            SecureField("API token (cat ~/LocalHarness/.api_token)", text: $token)
        }
    }
}
#endif
