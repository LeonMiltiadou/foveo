import AppKit
import SwiftUI

/// One finished (or running) plan, as Settings lists it.
struct HandsActivity: Identifiable, Equatable {
    let id: String
    let time: Date
    let intent: String
    let outcome: String
    let tookOver: Bool
}

/// What Studio → Hands shows. Read from disk and the system on appear and every few seconds while open;
/// reading never prompts (`AXIsProcessTrusted` only reports).
struct HandsSettingsSnapshot: Equatable {
    var enabled = false
    var accessibility = false
    var chrome: Bool?
    var clients = "mcp"
    var approval = "builtin"
    var trustMode = "promptless"
    var policyError: String?
    var recent: [HandsActivity] = []
    var agents: [HandsAgentRow] = []
    /// The machine Eyes sends to, when it is not this Mac. Hands still runs here.
    var eyesRemoteHost: String?
    /// Tidy desktop, and how long a quiet session lasts.
    var desktop = HandsDesktopSettings()
    var idleEndMinutes = 10
    /// Opt-in gentle ping when Asking or Your Turn fires while focused in another app (default OFF).
    var soundOnAttention = false

    /// A brand-new person can paste this into their agent and watch Hands answer.
    var canCopyTestPrompt: Bool { enabled && accessibility && agents.contains { $0.state != .notConnected } }

    /// A driver or an external controller decides, so Settings shows the policy read-only.
    var managed: Bool { clients == "driver-only" || approval == "external" }

    static func activity(from lines: [JSONObject], limit: Int = 6) -> [HandsActivity] {
        var intents = [String: String](), tookOver = Set<String>()
        for line in lines {
            let plan = line.string("plan_id")
            if line.string("kind") == "plan.received" { intents[plan] = line.string("intent") }
            if line.string("kind") == "human.took_over" { tookOver.insert(plan) }
        }
        return lines.filter { $0.string("kind") == "plan.finished" }.prefix(limit).map { line in
            let plan = line.string("plan_id")
            let steps = line["steps"] as? [JSONObject] ?? []
            let ran = steps.filter { $0.string("status") != "not_run" }.count
            let outcome: String
            switch line.string("status") {
            case "done": outcome = "Done · \(ran) step\(ran == 1 ? "" : "s")"
            case "unconfirmed": outcome = "Result unconfirmed"
            case "stopped_by_user": outcome = "Stopped by you"
            case "stopped": outcome = "Stopped"
            case "denied": outcome = "Not allowed"
            default: outcome = "Did not finish"
            }
            let intent = intents[plan].flatMap { $0.isEmpty ? nil : $0 } ?? "A plan"
            return HandsActivity(id: plan + line.string("time"), time: HandsClock.parse(line.string("time")) ?? Date(),
                                 intent: intent, outcome: outcome, tookOver: tookOver.contains(plan))
        }
    }
}

@MainActor
final class HandsSettingsModel: ObservableObject {
    @Published var snapshot: HandsSettingsSnapshot
    @Published var rehearsing = false
    @Published var rehearsalNote: String?
    @Published var error: String?
    @Published var promptCopied = false
    @Published var agentNote: String?
    private let live: Bool
    private var timer: Timer?
    private var reading = false
    @Published private(set) var connecting: Set<String> = []
    /// A Connect link for Foveo for Chrome is being made.
    @Published private(set) var chromeConnecting = false
    @Published var chromeNote: String?
    /// Live reactive Hands session shown at the top of Studio -> Hands while active or paused.
    let handsSession: HandsSession
    let handsActions: HandsSessionControlActions

    static let testPrompt = AgentTestPrompt.text

    /// The tab's model. Replaced in the design proofs with a fixed snapshot.
    static var make: @MainActor () -> HandsSettingsModel = { HandsSettingsModel() }

    init(
        snapshot: HandsSettingsSnapshot? = nil,
        session: HandsSession? = nil,
        actions: HandsSessionControlActions? = nil
    ) {
        live = snapshot == nil
        self.snapshot = snapshot ?? HandsSettingsSnapshot()
        self.handsSession = session ?? (snapshot == nil ? HandsService.shared.session : HandsSession())
        self.handsActions = actions ?? .live
    }

    func appear() {
        guard live else { return }
        refresh()
        timer?.invalidate()
        let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Just whether Hands is on, for the sidebar's pill. A cached read of hands.json; never prompts.
    func peek() {
        guard live else { return }
        let enabled = HandsService.shared.enabled
        if snapshot.enabled != enabled { snapshot.enabled = enabled }
    }

    func disappear() {
        timer?.invalidate()
        timer = nil
    }

    func refresh() {
        guard live else { return }
        let service = HandsService.shared
        let read = service.policy.read()
        var next = snapshot
        next.enabled = read.policy["enabled"] as? Bool ?? false
        next.clients = read.policy.string("clients").isEmpty ? "mcp" : read.policy.string("clients")
        next.approval = read.policy.string("approval").isEmpty ? "builtin" : read.policy.string("approval")
        next.trustMode = HandsRules.trustMode(of: read.policy)
        next.policyError = read.error
        next.desktop = HandsDesktopSettings(policy: read.policy)
        next.idleEndMinutes = read.policy["idle_end_minutes"] as? Int ?? 10
        next.soundOnAttention = HandsAttentionPrefs.shouldPlaySound()
        next.accessibility = service.accessibilityGranted
        next.recent = HandsSettingsSnapshot.activity(from: service.policy.recent(limit: 200))
        next.eyesRemoteHost = service.eyesIsRemote ? (URL(string: service.eyesAddress())?.host ?? "another machine") : nil
        snapshot = next
        Task { [weak self] in
            let chrome = await service.chromeConnected()
            self?.snapshot.chrome = chrome
        }
        readAgents(hub: service.inbox.hub, nodeOwned: service.inbox.isNodeOwned)
    }

    /// Agent configs can be large (`~/.claude.json`), so they are read off the main thread, one read at a time.
    /// The rows are built when the read lands, against Hands as it is then, never as it was when the read began.
    private func readAgents(hub: LocalHub?, nodeOwned: Bool) {
        guard !reading else { return }
        reading = true
        Task { [weak self] in
            let found = await Self.agentInputs(hub: hub, nodeOwned: nodeOwned)
            guard let self else { return }
            self.reading = false
            self.snapshot.agents = HandsAgentRow.rows(detected: found.detected, configured: found.configured,
                                                      sessions: found.sessions,
                                                      handsOn: self.snapshot.enabled && self.snapshot.clients == "mcp")
        }
    }

    private nonisolated static func agentInputs(hub: LocalHub?, nodeOwned: Bool) async
        -> (detected: [String], configured: Set<String>, sessions: [MCPClientSession]) {
        let connector = AgentConnector()
        let store = LocalInboxStore(directory: LocalInboxStore.directory)
        let client = try? BridgeClient(url: URL(string: BridgeSettings.defaultURL)!, manualToken: "", config: store.config)
        let configured = client.map { Set(connector.configuredAgents(token: $0.token).map(\.rawValue)) } ?? []
        var sessions = hub?.mcpClients() ?? []
        if hub == nil, nodeOwned, let names = try? await client?.connectedClients() {
            // The Node daemon owns the port: it names its connected clients, but not what their tool lists hold.
            sessions = names.map { MCPClientSession(id: $0, name: $0) }
        }
        return (connector.detected().map(\.rawValue), configured, sessions)
    }

    /// Adds Foveo to the agent's MCP config, the same way Settings → Connections does. The inbox lock can
    /// wait, so the work runs off the main thread.
    func connect(_ name: String) {
        guard live else {
            if let index = snapshot.agents.firstIndex(where: { $0.name == name }) {
                snapshot.agents[index] = HandsAgentRow(name: name, state: .configured)
            }
            return
        }
        guard Outside.allows("configure-agent"), let agent = AgentConnector.Agent(rawValue: name),
              !connecting.contains(name) else { return }
        // One write per agent at a time: a second click would race the first one's config file.
        connecting.insert(name)
        Task { [weak self] in
            let failure: String? = await Task.detached(priority: .userInitiated) {
                do {
                    let token = try LocalInboxStore(directory: LocalInboxStore.directory).prepare()
                    try AgentConnector().set(agent, enabled: true, token: token)
                    return nil
                } catch let failure as AgentConfigError {
                    return failure.errorDescription
                } catch {
                    return "Couldn’t update \(name). Check its settings file, or connect it in Settings → Connections."
                }
            }.value
            guard let self else { return }
            self.connecting.remove(name)
            self.error = failure
            if failure == nil { self.agentNote = "Added Foveo to \(name). Open \(name), or start a new chat, to connect." }
            self.refresh()
        }
    }

    /// Foveo for Chrome's Connect button: a one-time link from the hub on this Mac, opened in the default browser.
    func connectChrome() {
        guard live, Outside.allows("pair-browser") else { return }
        Task { [weak self] in
            await self?.connectChrome(mint: {
                let store = LocalInboxStore(directory: LocalInboxStore.directory)
                return try await BridgeClient(url: URL(string: BridgeSettings.defaultURL)!, manualToken: "", config: store.config)
                    .handsConnectURL()
            }, open: { NSWorkspace.shared.open($0) })
        }
    }

    /// Mints the link and opens it. Whatever browser is the default (Chrome, Dia, Arc…) gets it, and the
    /// row turns to Connected on its own once the extension starts listening.
    func connectChrome(mint: () async throws -> URL, open: (URL) -> Bool) async {
        guard !chromeConnecting else { return }
        chromeConnecting = true
        defer { chromeConnecting = false }
        do {
            let link = try await mint()
            guard open(link) else { throw BridgeError.unreachable }
            chromeNote = "Finish in the browser tab that just opened. The link works for five minutes."
        } catch {
            chromeNote = "Couldn’t make a Connect link. Check that Hands is on above, then try again."
        }
    }

    func copyTestPrompt() {
        if live { AgentTestPrompt.copy() }
        promptCopied = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.promptCopied = false
        }
    }

    func setEnabled(_ on: Bool) {
        guard live else { snapshot.enabled = on; return }
        do {
            try HandsService.shared.setEnabled(on)
            error = nil
        } catch {
            self.error = "Could not save: \(error.localizedDescription)"
        }
        refresh()
    }

    /// Tidy desktop: one setting changed, the rest kept, written to hands.json.
    func setDesktop(_ change: (inout HandsDesktopSettings) -> Void) {
        var next = snapshot.desktop
        change(&next)
        snapshot.desktop = next
        save(["desktop": ["tidy": next.tidy, "max_visible": next.maxVisible, "park": next.park, "on_end": next.onEnd] as JSONObject])
    }

    func setIdleEnd(_ minutes: Int) {
        snapshot.idleEndMinutes = minutes
        save(["idle_end_minutes": minutes])
    }

    func setTrustMode(_ mode: String) {
        let valid = ["promptless", "confirm_risky", "strict"].contains(mode) ? mode : "promptless"
        snapshot.trustMode = valid
        save(["trust_mode": valid])
    }

    func setSoundOnAttention(_ on: Bool) {
        snapshot.soundOnAttention = on
        guard live else { return }
        HandsAttentionPrefs.setPlaySound(on)
    }

    private func save(_ patch: JSONObject) {
        guard live else { return }
        let service = HandsService.shared
        do {
            _ = try service.policy.write(patch, store: LocalInboxStore(directory: service.policy.directory))
            error = nil
        } catch {
            self.error = "Could not save: \(error.localizedDescription)"
        }
    }

    func openAccessibility() { if live { HandsService.shared.openAccessibilitySettings() } }

    func rehearse() {
        guard live, !rehearsing else { return }
        let rehearsal = HandsService.shared.rehearsal
        rehearsing = true
        rehearsalNote = "Watch the pill at the top. Move the mouse to take over, press Resume, or press Esc twice to stop."
        rehearsal.finished = { [weak self] outcome in
            self?.rehearsing = false
            self?.rehearsalNote = outcome.message
        }
        rehearsal.start()
        // Nothing started (no Accessibility): the note says why, and Settings is one click away.
        if !rehearsal.isRunning { rehearsing = false }
    }
}

/// Studio → Hands, under the pane's header. Off by default; this is the only place it is turned on.
struct HandsSettingsView: View {
    @ObservedObject var model: HandsSettingsModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HandsSessionBanner(
                    snapshot: model.handsSession.snapshot,
                    compact: false,
                    actions: model.handsActions
                )
                if model.snapshot.managed || model.snapshot.policyError != nil { banner }
                SettingsGroup {
                    SettingsToggle("Let agents use this Mac",
                                   detail: model.snapshot.approval == "builtin"
                                    ? "Agents can use the windows you allow. Review requests and stop work in the Hands bar."
                                    : "Agents can use the windows you allow. Stop work at any time in the Hands bar.",
                                   isOn: Binding(get: { model.snapshot.enabled }, set: { model.setEnabled($0) }))
                    SettingsRow("Approval mode", detail: trustModeDetail, symbol: "checkmark.shield") {
                        Picker("Approval mode", selection: Binding(get: { model.snapshot.trustMode }, set: { model.setTrustMode($0) })) {
                            Text("Promptless").tag("promptless")
                            Text("Confirm risky").tag("confirm_risky")
                            Text("Strict").tag("strict")
                        }
                        .labelsHidden().pickerStyle(.segmented).fixedSize()
                    }
                    .disabled(model.snapshot.managed)
                }
                if let error = model.error { note(error) }
                agentsGroup
                SettingsGroup("Ready to go") {
                    check("Hands is on", ok: model.snapshot.enabled, detail: model.snapshot.enabled ? nil : "Turn it on above")
                    SettingsRow("Accessibility", detail: model.snapshot.accessibility
                                ? "Foveo can see and press controls in other apps"
                                : "Add Foveo in Privacy & Security, then come back", symbol: "hand.point.up.left") {
                        if model.snapshot.accessibility { status("Allowed", ok: true) }
                        else {
                            Button("Open System Settings…") { model.openAccessibility() }
                                .buttonStyle(StudioButton(small: true))
                        }
                    }
                    SettingsRow("Foveo for Chrome", detail: chromeDetail, symbol: "globe") { chromeAccessory }
                }
                if let chromeNote = model.chromeNote, model.snapshot.chrome != true { note(chromeNote) }
                tidyGroup
                SettingsGroup("You stay in control") {
                    SettingsRow("Take over in the active task", detail: "Working in another app can continue during background steps. Only you can resume.",
                                symbol: "cursorarrow.motionlines") { EmptyView() }
                    SettingsRow("Press Esc twice", detail: "Stops the plan", symbol: "escape") { Keycap("Esc Esc") }
                    SettingsRow("Stop shortcut", detail: "Works while a plan runs", symbol: "stop.circle") { Keycap(HandsStopHotKey.label) }
                    SettingsToggle("Play gentle sound when Foveo asks or hands back",
                                   detail: "Off by default. Plays a soft sound when Foveo needs you while you are focused in another app.",
                                   isOn: Binding(get: { model.snapshot.soundOnAttention }, set: { model.setSoundOnAttention($0) }))
                    SettingsRow("Try it on a sample", detail: model.rehearsalNote ?? "A practice form fills itself in. Take over whenever you like.",
                                symbol: "play.circle") {
                        Button(model.rehearsing ? "Running…" : "Try It") { model.rehearse() }
                            .buttonStyle(StudioButton(small: true))
                            .disabled(model.rehearsing)
                    }
                }
                SettingsGroup("Recent activity") {
                    if model.snapshot.recent.isEmpty {
                        SettingsRow("Nothing yet", detail: "Plans agents run on this Mac show up here for a week") { EmptyView() }
                    } else {
                        ForEach(model.snapshot.recent) { item in
                            SettingsRow(item.intent, detail: item.outcome + (item.tookOver ? " · you took over" : "")) {
                                Text(item.time, style: .relative).font(.system(size: 11.5)).foregroundStyle(FoveoTheme.secondary)
                            }
                        }
                    }
                }
                note("Passwords, password managers, security prompts, the login window, Foveo itself, screenshot redaction and Esc×2 stop are always active in every mode. Any custom deny or ask lists in ~/.foveo/hands.json still apply.")
            }
            .studioReadable()
        }
        .onAppear { model.appear() }
        .onDisappear { model.disappear() }
    }

    // MARK: Tidy desktop

    @ViewBuilder private var tidyGroup: some View {
        let desktop = model.snapshot.desktop
        SettingsGroup("Tidy desktop") {
            SettingsToggle("Keep agent windows tidy",
                           detail: "Only windows opened through Hands count. Windows opened elsewhere stay where they are.",
                           isOn: Binding(get: { desktop.tidy }, set: { on in model.setDesktop { $0.tidy = on } }))
            SettingsRow("Agent windows on screen", detail: "Per display on each desktop") {
                Picker("Agent windows on screen", selection: Binding(get: { desktop.maxVisible }, set: { value in model.setDesktop { $0.maxVisible = value } })) {
                    Text("1").tag(1)
                    Text("2").tag(2)
                    Text("3").tag(3)
                    Text("No limit").tag(0)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            .disabled(!desktop.tidy)
            SettingsRow("Tuck extra windows away by", detail: desktop.park == "auto"
                        ? "Hide a single-window app or minimize the extra window"
                        : "Minimizing them to the Dock") {
                Picker("Tuck extra windows away by", selection: Binding(get: { desktop.park }, set: { value in model.setDesktop { $0.park = value } })) {
                    Text("Automatic").tag("auto")
                    Text("Minimizing").tag("minimize")
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            .disabled(!desktop.tidy)
            SettingsRow("When a session ends", detail: desktop.onEnd == "hide"
                        ? "Agent windows are tucked away"
                        : desktop.onEnd == "close_opened"
                        ? "Clean agent windows are closed (unsaved windows stay open)"
                        : "Agent windows stay where they are") {
                Picker("When a session ends", selection: Binding(get: { desktop.onEnd }, set: { value in model.setDesktop { $0.onEnd = value } })) {
                    Text("Leave").tag("leave")
                    Text("Hide").tag("hide")
                    Text("Close opened").tag("close_opened")
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            SettingsRow("End an idle session after", detail: "The bar goes when your agent has been quiet this long") {
                Picker("End an idle session after", selection: Binding(get: { model.snapshot.idleEndMinutes }, set: { model.setIdleEnd($0) })) {
                    Text("5 minutes").tag(5)
                    Text("10 minutes").tag(10)
                    Text("30 minutes").tag(30)
                    Text("1 hour").tag(60)
                    Text("Never").tag(0)
                    if ![5, 10, 30, 60, 0].contains(model.snapshot.idleEndMinutes) {
                        Text("\(model.snapshot.idleEndMinutes) minutes").tag(model.snapshot.idleEndMinutes)
                    }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize()
            }
        }
    }

    // MARK: AI agents

    @ViewBuilder private var agentsGroup: some View {
        SettingsGroup("AI agents on this Mac") {
            if model.snapshot.agents.isEmpty {
                SettingsRow("No AI agents found on this Mac",
                            detail: "Install Claude Code, Claude Desktop, Cursor or another MCP client, then come back",
                            symbol: "sparkles") { EmptyView() }
            }
            ForEach(model.snapshot.agents) { row in
                SettingsRow(row.name, detail: agentDetail(row), symbol: "sparkles") { agentAccessory(row) }
            }
        }
        if let added = model.agentNote { note(added) }
        if let host = model.snapshot.eyesRemoteHost {
            note("Screenshots still go to \(host). Agents on this Mac reach Hands here, on this Mac only.")
        }
    }

    private func agentDetail(_ row: HandsAgentRow) -> String {
        switch row.state {
        case .liveWithHands: "Connected · Hands tools loaded"
        case .needsReload: "Connected before Hands was on. Start a new chat or reload \(row.name)."
        case .configured where row.live: model.snapshot.enabled ? "Connected" : "Connected · Turn Hands on above to let it act"
        case .configured: "Set up · Open or reload \(row.name) to connect"
        case .notConnected: row.connectable ? "Not connected" : "Not connected · Add Foveo in its MCP settings"
        }
    }

    @ViewBuilder private func agentAccessory(_ row: HandsAgentRow) -> some View {
        switch row.state {
        case .liveWithHands: status("Ready", ok: true)
        case .needsReload: pill("Reload to enable Hands", tint: MacChrome.star)
        case .configured: status(row.live ? "Connected" : "Configured", ok: false)
        case .notConnected:
            if row.connectable {
                Button("Connect") { model.connect(row.name) }.buttonStyle(StudioButton(small: true))
                    .disabled(model.connecting.contains(row.name))
            }
        }
    }

    private func pill(_ text: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(tint).frame(width: 7, height: 7)
            Text(text).font(.system(size: 12, weight: .medium)).foregroundStyle(FoveoTheme.ink)
        }
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(tint.opacity(0.14), in: Capsule())
    }

    @ViewBuilder private var chromeAccessory: some View {
        if model.snapshot.chrome == true {
            status("Connected", ok: true)
        } else {
            HStack(spacing: 10) {
                status("Not connected", ok: false)
                if model.snapshot.enabled {
                    Button("Connect") { model.connectChrome() }.buttonStyle(StudioButton(small: true))
                        .disabled(model.chromeConnecting)
                }
            }
        }
    }

    private var trustModeDetail: String {
        switch model.snapshot.trustMode {
        case "confirm_risky":
            "Runs ordinary clicks and benign menus without prompts; asks before destructive or external actions and sensitive apps."
        case "strict":
            "Asks before every submit, non-allowlisted menu and built-in ask-first app."
        default:
            "Zero routine prompts. Silent guards (passwords, Keychain, redaction and Esc×2 stop) stay on."
        }
    }

    private var chromeDetail: String {
        if model.snapshot.chrome == true { return "Browser tabs go to the extension" }
        return model.snapshot.enabled ? "Optional. Connect lets agents use your browser tabs too"
            : "Optional. Turn Hands on above, then connect your browser"
    }

    private var banner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.fill").font(.system(size: 12, weight: .semibold)).foregroundStyle(FoveoTheme.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.snapshot.policyError != nil ? "Hands settings file has a problem" : "Managed by your agent setup")
                    .font(.system(size: 12.5, weight: .semibold))
                Text(model.snapshot.policyError.map { "Hands stays off until ~/.foveo/hands.json is fixed: \($0)" }
                     ?? (model.snapshot.approval == "external"
                         ? "Your setup handles approvals outside the Hands bar. Change this in ~/.foveo/hands.json."
                         : "Only your configured driver can run plans. Change this in ~/.foveo/hands.json."))
                    .font(.system(size: 11.5)).foregroundStyle(FoveoTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(MacChrome.group, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(MacChrome.line2, lineWidth: 0.5))
    }

    private func check(_ title: String, ok: Bool, detail: String?) -> some View {
        SettingsRow(title, detail: detail, symbol: "power") { status(ok ? "On" : "Off", ok: ok) }
    }

    private func status(_ text: String, ok: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(ok ? FoveoTheme.ready : FoveoTheme.tertiary)
            Text(text).font(.system(size: 12, weight: .medium)).foregroundStyle(ok ? FoveoTheme.ink : FoveoTheme.secondary)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(FoveoTheme.secondary)
            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
    }
}
