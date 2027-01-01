import SwiftUI

/// Studio → Settings → Connections: one Hub that your agents read from (this Mac, or another machine over
/// Tailscale), and a link to pair a browser with that Hub.
struct BridgeSettingsView: View {
    @State var setup = BridgeSetup()

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                BridgeControls(setup: setup)
                    .studioReadable()
            }
            .task(id: setup.manualExpanded) {
                guard setup.manualExpanded else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation { scroll.scrollTo("manual", anchor: .bottom) }
            }
        }
    }
}

struct BridgeControls: View {
    @Bindable var setup: BridgeSetup
    @AppStorage(BridgeSettings.urlKey) private var savedAddress = BridgeSettings.defaultURL

    @Environment(InboxActivity.self) private var studio: InboxActivity?
    @AppStorage(BrowserLink.key) private var lastBrowserLink: String?
    @State private var refreshID = 0
    @State private var checkedDestination: String?
    @State private var copiedDiagnostics = false
    @FocusState private var codeFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            readinessStrip
            hubSection
            browserSection
            handsAndSampleSection
            if !setup.missingPermissions.isEmpty {
                permissionsSection
            }
            if let mismatch = setup.versionMismatchNote {
                Label(mismatch, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12)).foregroundStyle(MacChrome.coralText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
            if let notice = setup.notice {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(notice).font(.system(size: 12)).foregroundStyle(FoveoTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if setup.failedConfigSnippet != nil {
                        Spacer(minLength: 4)
                        Button(setup.snippetCopied ? "Copied" : "Copy config snippet") {
                            setup.copyFailedConfigSnippet()
                        }
                        .buttonStyle(StudioButton(small: true))
                    }
                }
                .padding(.horizontal, 4)
            }
            manualDisclosure
        }
        .disabled(setup.checking)
        .task(id: refreshID) { await setup.discovery.run() }
        .task(id: setup.saved) {
            if !Outside.isInert {
                setup.refreshPermissions()
                await setup.refreshHandsStatus()
            }
            await setup.refresh()
            if setup.usingLocal { await setup.followHandshakes() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !Outside.isInert {
                setup.refreshPermissions()
                Task { await setup.refreshHandsStatus() }
            }
            if setup.token.isEmpty && setup.code.isEmpty { Task { await setup.refresh() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .bridgePaired)) { _ in
            guard !setup.checking else { return }
            setup.destinationChanged(BridgeSettings.address)
        }
        .onChange(of: savedAddress, initial: true) {
            guard !Outside.isInert, savedAddress != setup.saved else { return }
            setup.destinationChanged(savedAddress)
        }
        .onDisappear { setup.token = ""; setup.code = "" }
    }

    /// A grouped card, as in the other Settings tabs.
    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .background(MacChrome.group, in: RoundedRectangle(cornerRadius: 10))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(MacChrome.line2, lineWidth: 0.5))
    }

    private var currentBrowserStatus: BrowserStatus {
        let online = studio.map { $0.destination == setup.saved && $0.online } ?? setup.connected
        return browser.status(hub: setup.saved, record: lastBrowserLink, online: online)
    }

    /// Compact truthful four-state readiness bar at the top of Connections.
    private var readinessStrip: some View {
        let state = setup.readiness(browserStatus: currentBrowserStatus)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                readinessPill("Configured", ok: state.configured)
                readinessPill("Agent connected", ok: state.agentConnected)
                readinessPill("Browser connected", ok: state.browserConnected)
                readinessPill("Sample passed", ok: state.samplePassed, highlight: true)
                Spacer(minLength: 0)
            }
            HStack(spacing: 5) {
                readinessPill("Configured", ok: state.configured)
                readinessPill("Agent", ok: state.agentConnected)
                readinessPill("Browser", ok: state.browserConnected)
                readinessPill("Sample", ok: state.samplePassed, highlight: true)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 2)
    }

    private func readinessPill(_ title: String, ok: Bool, highlight: Bool = false) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(ok ? (highlight ? FoveoTheme.ready : FoveoTheme.ink) : MacChrome.faint)
                .frame(width: 5, height: 5)
            Text(title)
                .font(.system(size: 10.5, weight: ok ? .semibold : .medium))
                .foregroundStyle(ok ? (highlight ? FoveoTheme.ready : FoveoTheme.ink) : FoveoTheme.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 7).frame(height: 22)
        .background(ok && highlight ? FoveoTheme.readySoft : MacChrome.fill2, in: Capsule())
        .overlay(Capsule().strokeBorder(MacChrome.line, lineWidth: 0.5))
        .fixedSize()
    }

    private var hubSection: some View {
        let remoteHost = setup.activeRemoteHost
        let peers = setup.discovery.machines.filter { $0.id != remoteHost }
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                SectionLabel("Hub")
                Text("· where your agents read pins").font(.system(size: 12)).foregroundStyle(MacChrome.faint)
                Spacer()
                if setup.discovery.searching {
                    ProgressView().controlSize(.mini)
                }
                ChromeIconButton(symbol: "arrow.clockwise", help: "Look for Hubs again", size: 22) {
                    refreshID += 1
                    Task { await setup.refresh() }
                }
                .accessibilityLabel("Refresh connections")
            }
            .padding(.horizontal, 4)

            card {
                if let host = remoteHost {
                    activeRemoteRow(host: host)
                    Hairline()
                }
                thisMacRow
                if setup.usingLocal {
                    localAppsSection
                }
                ForEach(peers) { machine in
                    Hairline()
                    discoveredMachineRow(machine)
                }
            }

            if !setup.usingLocal, HandsPolicyStore(directory: LocalInboxStore.directory).enabled {
                // Hands never follows Eyes to another machine: it stays on this Mac's own loopback hub.
                HStack(spacing: 6) {
                    Label("Hands stays on this Mac, whichever Hub you use.", systemImage: "hand.point.up.left")
                        .foregroundStyle(FoveoTheme.secondary)
                    Button("Open Hands →") { FoveoStudioWindow.showHands() }
                        .buttonStyle(.plain).foregroundStyle(MacChrome.coralText).fontWeight(.medium)
                        .accessibilityLabel("Open Hands")
                }
                .font(.system(size: 12)).lineLimit(1)
                .padding(.horizontal, 4).padding(.top, 3)
            }
            if let message = errorBanner {
                Label(message, systemImage: "info.circle")
                    .font(.system(size: 12)).foregroundStyle(FoveoTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4).padding(.top, 3)
            }
        }
    }

    private var errorBanner: String? {
        guard !setup.checking, let message = setup.status, !message.isEmpty else { return nil }
        if setup.connected && setup.usingLocal && message == "Ready on this Mac" { return nil }
        if setup.connected && message.hasPrefix("Connected ·") { return nil }
        return message
    }

    private func machineIcon(_ symbol: String, active: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(active ? MacChrome.coralText : FoveoTheme.secondary)
            .frame(width: 30, height: 30)
            .background(active ? MacChrome.coralTint : MacChrome.fill2, in: RoundedRectangle(cornerRadius: 7))
    }

    private func rowText(_ title: String, _ detail: String, strong: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 13, weight: strong ? .semibold : .medium)).lineLimit(1).truncationMode(.middle)
            Text(detail).font(.system(size: 11.5)).foregroundStyle(FoveoTheme.secondary).lineLimit(1)
        }
    }

    private func activeRemoteRow(host: String) -> some View {
        let network = setup.discovery.machines.first { $0.id == host }?.network
            ?? (host.hasSuffix(".ts.net") ? "Tailscale" : "Remote machine")
        return HStack(spacing: 12) {
            machineIcon("server.rack", active: true)
            rowText(InboxActivity.displayHost(host), "\(network) Hub", strong: true)
            Spacer(minLength: 8)
            if setup.checking && setup.connecting == nil {
                ProgressView().controlSize(.small)
                Text("Checking…").font(.callout).foregroundStyle(.secondary)
            } else if setup.connected {
                StatusLabel(title: "In use", color: FoveoTheme.ready)
            } else {
                StatusLabel(title: "Offline", color: FoveoTheme.tertiary)
                Button("Retry") { Task { await setup.refresh() } }
                    .buttonStyle(StudioButton(small: true))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .help(setup.saved)
    }

    private func discoveredMachineRow(_ machine: NearbyMachine) -> some View {
        HStack(spacing: 12) {
            machineIcon("server.rack", active: false)
            rowText(machine.name, "\(machine.network) Hub")
            Spacer(minLength: 8)
            if setup.connecting == machine.id {
                ProgressView().controlSize(.small)
                Text("Connecting…").font(.callout).foregroundStyle(.secondary)
            } else {
                Button("Use") { Task { await setup.connect(machine) } }
                    .buttonStyle(StudioButton(small: true))
                    .accessibilityLabel("Connect to \(machine.name)")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .help(machine.address.absoluteString)
    }

    private var thisMacRow: some View {
        HStack(spacing: 12) {
            machineIcon("laptopcomputer", active: setup.usingLocal)
            rowText("This Mac", "Built-in Hub", strong: setup.usingLocal)
            Spacer(minLength: 8)
            if setup.usingLocal {
                if setup.checking && setup.connecting == nil {
                    ProgressView().controlSize(.small)
                    Text("Checking…").font(.callout).foregroundStyle(.secondary)
                } else if setup.connected {
                    StatusLabel(title: "In use", color: FoveoTheme.ready)
                } else if setup.rejectedLocalURL != nil {
                    Button("Use Automatic") { Task { await setup.check(.useAutomatic) } }
                        .buttonStyle(StudioButton(small: true))
                } else {
                    StatusLabel(title: "Offline", color: FoveoTheme.tertiary)
                }
            } else {
                Button("Use") { Task { await setup.switchToMac() } }
                    .buttonStyle(StudioButton(small: true))
                    .accessibilityLabel("Use This Mac")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }

    @ViewBuilder
    private var localAppsSection: some View {
        if setup.rejectedLocalURL == nil {
            Hairline()
            VStack(spacing: 0) {
                if setup.agents.isEmpty {
                    Text("Open your agent app once, then refresh to connect it here.")
                        .font(.system(size: 12)).foregroundStyle(FoveoTheme.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 10)
                } else {
                    ForEach(setup.agents, id: \.self) { name in
                        if name != setup.agents.first { Hairline() }
                        HStack(spacing: 10) {
                            Monogram(name: name)
                            Text(name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                            Spacer(minLength: 8)
                            if let message = setup.agentStatus(name) {
                                if message == "Connected" {
                                    StatusLabel(title: message, color: FoveoTheme.ready)
                                } else {
                                    Text(message).font(.system(size: 11)).foregroundStyle(FoveoTheme.secondary)
                                        .lineLimit(1).truncationMode(.tail)
                                }
                            }
                            Toggle(name, isOn: Binding(get: { setup.enabled.contains(name) },
                                                       set: { setup.toggle(name, on: $0) }))
                                .toggleStyle(.coral).accessibilityLabel(name)
                        }
                        .frame(minHeight: 36)
                    }
                }
            }
            .padding(.leading, 58).padding(.trailing, 14)
            .disabled(!setup.connected)
        }
    }

    private static let extensionInstallURL = URL(string: "https://usefoveo.com/#install")!

    private var browser: BrowserCheck { studio?.browser ?? setup.browser }

    private func checkBrowser() async {
        guard !Outside.isInert, !Task.isCancelled, setup.connected,
              BrowserLink.read(lastBrowserLink)?.receipt != nil,
              let active = try? setup.client ?? BridgeSettings.client() else { return }
        await browser.refresh(hub: setup.saved, record: lastBrowserLink, client: active)
    }

    private var browserSection: some View {
        let hub = setup.usingLocal ? "This Mac" : BrowserLink.address(setup.saved)
        let online = studio.map { $0.destination == setup.saved && $0.online } ?? setup.connected
        let status = browser.status(hub: setup.saved, record: lastBrowserLink, online: online)
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                SectionLabel("Browser")
                Spacer()
                Button("Get the Extension") {
                    if Outside.allows("open-extension-link") { NSWorkspace.shared.open(Self.extensionInstallURL) }
                }
                .buttonStyle(.link).font(.system(size: 12))
            }
            .padding(.horizontal, 4)
            card {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        machineIcon("globe", active: status.linked)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Browser Extension").font(.system(size: 13, weight: .medium))
                            Text(status.title).font(.system(size: 12, weight: .medium))
                        }
                        Spacer(minLength: 0)
                        Button("Check") {
                            let address = setup.saved
                            checkedDestination = address
                            Task {
                                await setup.refresh()
                                guard setup.connected, address == setup.saved else { return }
                                await checkBrowser()
                            }
                        }
                        .buttonStyle(StudioButton(small: true))
                    }
                    Text(status.detail(hub)).font(.system(size: 12)).foregroundStyle(FoveoTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if checkedDestination == setup.saved {
                        Hairline()
                        Text("In the extension, open Settings → Advanced. Compare the Hub address below with what the extension shows. If they differ, use Copy to keep your note.")
                            .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Text(verbatim: BrowserLink.address(setup.saved))
                                .font(MacChrome.mono).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Button("Hide address") { checkedDestination = nil }
                                .buttonStyle(.link).font(.system(size: 11))
                        }
                    }
                    HStack(spacing: 8) {
                        Button("Pair Browser") { Task { await setup.pairBrowser() } }
                            .buttonStyle(StudioButton(primary: status == .unknown, small: true))
                            .disabled(!setup.connected)
                            .help("Opens a one-time link for \(hub) in your default browser")
                        Button("Copy Link") { Task { await setup.copyPairLink() } }
                            .disabled(!setup.connected)
                            .help("Copy a five-minute link for another browser profile")
                        Spacer(minLength: 0)
                        Button("Open Inbox") {
                            if Outside.allows("open-inbox") { FoveoStudioWindow.show(.inbox) }
                        }
                    }
                    .buttonStyle(StudioButton(small: true))
                }
                .padding(.horizontal, 14).padding(.vertical, 9)
            }
        }
        .task(id: [setup.saved, lastBrowserLink ?? "", String(setup.connected)]) {
            if studio == nil { await checkBrowser() }
        }
        .onChange(of: setup.saved) { checkedDestination = nil }
        .onChange(of: status) {
            if status.linked || status == .missing { setup.clearBrowserNotice() }
            if status.isVerified { setup.eyesLeg = .connected }
        }
    }

    private var handsAndSampleSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                SectionLabel("Control & Sample")
                Text("· Hands stays off until you enable it").font(.system(size: 12)).foregroundStyle(MacChrome.faint)
                Spacer()
                Button("Open Hands →") { FoveoStudioWindow.showHands() }
                    .buttonStyle(.link).font(.system(size: 12))
            }
            .padding(.horizontal, 4)

            card {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 12) {
                        machineIcon("hand.point.up.left", active: setup.handsEnabled)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Allow control (Hands)").font(.system(size: 13, weight: .medium))
                            Text(handsSubtitle).font(.system(size: 11.5)).foregroundStyle(FoveoTheme.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Toggle("Allow control (Hands)", isOn: Binding(
                            get: { setup.handsEnabled },
                            set: { setup.setHandsEnabled($0) }
                        ))
                        .toggleStyle(.coral).labelsHidden()
                        .accessibilityLabel("Allow control (Hands)")
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)

                    if setup.handsEnabled {
                        Hairline()
                        HStack(spacing: 8) {
                            if setup.handsChromeConnected == true {
                                StatusLabel(title: "Browser Hands connected", color: FoveoTheme.ready)
                            } else {
                                Button(setup.handsConnecting ? "Connecting…" : "Connect Browser Hands") {
                                    Task { await setup.connectBrowserHands() }
                                }
                                .buttonStyle(StudioButton(primary: !setup.usingLocal, small: true))
                                .disabled(setup.handsConnecting)
                            }
                            if setup.usingLocal && setup.connected && !currentBrowserStatus.isVerified && setup.handsChromeConnected != true {
                                Button("Connect Both") {
                                    Task { await setup.connectBrowserBoth() }
                                }
                                .buttonStyle(StudioButton(small: true))
                                .disabled(setup.handsConnecting)
                                .help("Opens one local link with separate one-use codes for Eyes and Hands")
                            }
                            if setup.eyesLeg.isFailed {
                                Button("Retry Eyes") { Task { await setup.pairBrowser() } }
                                    .buttonStyle(StudioButton(small: true))
                            }
                            if setup.handsLeg.isFailed {
                                Button("Retry Hands") { Task { await setup.connectBrowserHands() } }
                                    .buttonStyle(StudioButton(small: true))
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 8)
                    }

                    Hairline()
                    HStack(spacing: 10) {
                        machineIcon("play.circle", active: setup.samplePassed)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Verify on harmless sample").font(.system(size: 13, weight: .medium))
                            Text(sampleSubtitle).font(.system(size: 11.5))
                                .foregroundStyle(setup.samplePassed ? FoveoTheme.ready : FoveoTheme.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Button(setup.sampleState == .running ? "Testing…" : "Test on sample") {
                            setup.runSampleTest()
                        }
                        .buttonStyle(StudioButton(primary: !setup.samplePassed && setup.connected, small: true))
                        .disabled(setup.sampleState == .running)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                }
            }
        }
    }

    private var handsSubtitle: String {
        if !setup.handsEnabled {
            return setup.usingLocal
                ? "Off by default. Captures and Copy work with zero setup."
                : "Off by default. Always runs on This Mac, separate from remote captures."
        }
        return setup.usingLocal
            ? "On for This Mac. Separate grant from sending captures."
            : "On for This Mac only; captures still go to \(BrowserLink.address(setup.saved))."
    }

    private var sampleSubtitle: String {
        switch setup.sampleState {
        case .idle:
            return setup.handsEnabled
                ? "Runs a safe rehearsal on Foveo’s local sample form without touching your apps."
                : "Checks Screen Recording and your Hub without creating inbox clutter."
        case .running:
            return "Running harmless sample verification…"
        case .passed(let text):
            return text
        case .failed(let text):
            return text
        }
    }

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            SectionLabel("Missing macOS permissions")
                .padding(.horizontal, 4)
            card {
                VStack(spacing: 0) {
                    ForEach(setup.missingPermissions) { permission in
                        if permission != setup.missingPermissions.first { Hairline() }
                        HStack(spacing: 12) {
                            machineIcon(permission == .screenRecording ? "record.circle" : "hand.raised", active: setup.resumeStep == permission)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(permission.title).font(.system(size: 13, weight: .medium))
                                Text(setup.resumeStep == permission ? "Return here after allowing \(permission.title) to continue." : permission.detail)
                                    .font(.system(size: 11.5)).foregroundStyle(FoveoTheme.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 8)
                            if permission == .screenRecording && setup.resumeStep == .screenRecording {
                                Button("Reopen Foveo") { ScreenCapturePermission.relaunch() }
                                    .buttonStyle(StudioButton(small: true))
                            }
                            Button(permission.openLabel) { setup.openMissingPermission(permission) }
                                .buttonStyle(StudioButton(primary: true, small: true))
                        }
                        .padding(.horizontal, 14).padding(.vertical, 7)
                    }
                }
            }
        }
    }

    private var manualDisclosure: some View {
        DisclosureGroup(isExpanded: $setup.manualExpanded) {
            manual.padding(.top, 10).id("manual")
        } label: {
            Text("Connect to another Hub manually")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(FoveoTheme.secondary)
        }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 12) {
                if let version = AppVersion.display() {
                    Text("v\(version)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(MacChrome.faint)
                }
                Button("Open Logs") { DiagnosticLog.openLogsFolder() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(FoveoTheme.secondary)
                Button(copiedDiagnostics ? "Copied" : "Copy Diagnostics") {
                    DiagnosticLog.copyDiagnosticsToClipboard(
                        appVersion: AppVersion.display() ?? AppVersion.current(),
                        bridgeAddress: setup.saved,
                        hubVersion: setup.hubVersion,
                        handsEnabled: setup.handsEnabled
                    )
                    copiedDiagnostics = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        copiedDiagnostics = false
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(FoveoTheme.secondary)
            }
        }
        .onChange(of: setup.manualHint) {
            if setup.manualHint != nil { codeFocused = true }
        }
    }

    private var manual: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !setup.useToken {
                Text(setup.manualHint ?? "Open a pairing link from your agent, or enter the Hub address and its 6-character code.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                GridRow {
                    Text("Hub address")
                    TextField("https://your-host.example.com", text: Binding(get: { setup.address }, set: setup.editAddress))
                        .accessibilityLabel("Machine address")
                }
                GridRow {
                    Text(setup.useToken ? "Access token" : "Pairing code")
                    HStack {
                        if setup.useToken {
                            SecureField("Paste your token", text: $setup.token).accessibilityLabel("Access token")
                        } else {
                            TextField("ABC-234", text: $setup.code).focused($codeFocused).font(.system(.body, design: .monospaced))
                                .accessibilityLabel("Six-character pairing code").frame(width: 112)
                            Spacer()
                        }
                        if setup.checking && setup.connecting == nil { ProgressView().controlSize(.small) }
                        Button("Connect") { Task { await setup.connectManual() } }
                            .buttonStyle(StudioButton(primary: true, small: true))
                            .disabled(setup.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                      (setup.useToken ? setup.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                                      : PairLink.normalized(setup.code) == nil))
                    }
                }
            }.textFieldStyle(.roundedBorder)
            .onChange(of: setup.code + setup.token) {
                if !setup.code.isEmpty || !setup.token.isEmpty { setup.status = nil; setup.manualExpanded = true }
            }
            Button(setup.useToken ? "Use a pairing code" : "Use a token instead") {
                setup.useToken.toggle()
                setup.code = ""
                setup.token = ""
                setup.status = nil
                setup.manualExpanded = true
            }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(FoveoTheme.secondary)
        }
        .padding(14)
        .background(MacChrome.group, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(MacChrome.line2, lineWidth: 0.5))
    }
}

/// A small rounded tile with an agent's initials, so the list scans like the design.
private struct Monogram: View {
    let name: String

    var body: some View {
        let letters = name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined()
        Text(letters.isEmpty ? "?" : letters.uppercased())
            .font(.system(size: 9.5, weight: .bold)).foregroundStyle(FoveoTheme.secondary)
            .frame(width: 22, height: 22)
            .background(MacChrome.fill2, in: RoundedRectangle(cornerRadius: 5))
    }
}
