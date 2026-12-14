import SwiftUI

/// Settings → Connections: one Hub that your agents read from (this Mac, or another machine over
/// Tailscale), and Chrome paired to that same Hub.
struct BridgeSettingsView: View {
    @State var setup = BridgeSetup()

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                BridgeControls(setup: setup)
                    .padding(.top, 18)
                    .padding(.bottom, 22)
                    .padding(.horizontal, 20)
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

    @State private var refreshID = 0
    @FocusState private var codeFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            hubSection
            chromeSection
            if let notice = setup.notice {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(notice).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if setup.failedConfigSnippet != nil {
                        Spacer(minLength: 4)
                        Button(setup.snippetCopied ? "Copied" : "Copy config snippet") {
                            setup.copyFailedConfigSnippet()
                        }
                        .buttonStyle(StudioButton(small: true))
                    }
                }
                .padding(.horizontal, 2)
            }
            manualDisclosure
        }
        .disabled(setup.checking)
        .task(id: refreshID) { await setup.discovery.run() }
        .task(id: setup.saved) {
            await setup.refresh()
            if setup.usingLocal { await setup.followHandshakes() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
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

    private func sectionHeader(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 13, weight: .semibold))
            Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var hubSection: some View {
        let remoteHost = setup.activeRemoteHost
        let peers = setup.discovery.machines.filter { $0.id != remoteHost }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                sectionHeader("Hub", detail: "Your agents read pins from one Hub. Foveo for Mac and Chrome both send to it.")
                Spacer()
                if setup.discovery.searching {
                    ProgressView().controlSize(.mini).padding(.top, 4)
                }
                Button {
                    refreshID += 1
                    Task { await setup.refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise").foregroundStyle(.secondary).frame(width: 26, height: 26)
                }
                .buttonStyle(QuietButton())
                .help("Look for Hubs again")
                .accessibilityLabel("Refresh connections")
            }

            VStack(spacing: 0) {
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
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .studioCard()

            if let message = errorBanner {
                Label(message, systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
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
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(active ? FoveoTheme.accent : FoveoTheme.ink)
            .frame(width: 34, height: 34)
            .background(active ? FoveoTheme.accentSoft : FoveoTheme.panel, in: RoundedRectangle(cornerRadius: 8))
    }

    private func activeRemoteRow(host: String) -> some View {
        let network = setup.discovery.machines.first { $0.id == host }?.network
            ?? (host.hasSuffix(".ts.net") ? "Tailscale" : "Remote machine")
        return HStack(spacing: 12) {
            machineIcon("server.rack", active: true)
            VStack(alignment: .leading, spacing: 2) {
                Text(InboxActivity.displayHost(host)).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                Text("\(network) Hub").font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if setup.checking && setup.connecting == nil {
                ProgressView().controlSize(.small)
                Text("Checking…").font(.callout).foregroundStyle(.secondary)
            } else if setup.connected {
                StatusLabel(title: "In use", color: FoveoTheme.accent)
            } else {
                StatusLabel(title: "Offline", color: FoveoTheme.tertiary)
                Button("Retry") { Task { await setup.refresh() } }
                    .buttonStyle(StudioButton(small: true))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .help(setup.saved)
    }

    private func discoveredMachineRow(_ machine: NearbyMachine) -> some View {
        HStack(spacing: 12) {
            machineIcon("server.rack", active: false)
            VStack(alignment: .leading, spacing: 2) {
                Text(machine.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text("\(machine.network) Hub").font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if setup.connecting == machine.id {
                ProgressView().controlSize(.small)
                Text("Connecting…").font(.callout).foregroundStyle(.secondary)
            } else {
                Button("Use") { Task { await setup.connect(machine) } }
                    .buttonStyle(StudioButton(primary: machine.canConnectDirectly, small: true))
                    .accessibilityLabel("Connect to \(machine.name)")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .help(machine.address.absoluteString)
    }

    private var thisMacRow: some View {
        HStack(spacing: 12) {
            machineIcon("laptopcomputer", active: setup.usingLocal)
            VStack(alignment: .leading, spacing: 2) {
                Text("This Mac").fontWeight(setup.usingLocal ? .semibold : .medium)
                Text("Built-in Hub").font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if setup.usingLocal {
                if setup.checking && setup.connecting == nil {
                    ProgressView().controlSize(.small)
                    Text("Checking…").font(.callout).foregroundStyle(.secondary)
                } else if setup.connected {
                    StatusLabel(title: "In use", color: FoveoTheme.accent)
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
        .padding(.horizontal, 14).padding(.vertical, 12)
    }

    @ViewBuilder
    private var localAppsSection: some View {
        if setup.rejectedLocalURL == nil {
            Hairline()
            VStack(spacing: 0) {
                if setup.agents.isEmpty {
                    Text("Open your agent app once, then refresh to connect it here.")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 11)
                } else {
                    ForEach(setup.agents, id: \.self) { name in
                        if name != setup.agents.first { Hairline() }
                        HStack(spacing: 10) {
                            Text(name).font(.callout.weight(.medium))
                            Spacer(minLength: 8)
                            if let message = setup.agentStatus(name) {
                                if message == "Connected" {
                                    StatusLabel(title: message, color: FoveoTheme.accent)
                                } else {
                                    Text(message).font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.tail)
                                }
                            }
                            Toggle(name, isOn: Binding(get: { setup.enabled.contains(name) },
                                                       set: { setup.toggle(name, on: $0) }))
                                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                        }
                        .frame(minHeight: 38)
                    }
                }
            }
            .padding(.leading, 60).padding(.trailing, 14)
            .background(FoveoTheme.panel.opacity(0.45))
            .disabled(!setup.connected)
        }
    }

    private static let extensionInstallURL = URL(string: "https://usefoveo.com/#install")!

    /// What the Chrome card says about Chrome and this Mac's Hub.
    static func chromeStatus(_ sync: ChromePairing.Sync, hub: String) -> String {
        switch sync {
        case .notPaired: "Pin live web pages into the same Inbox."
        case .sameHub: "Paired with \(hub), the same Hub as this Mac."
        case .otherHub(let other): "Last paired with \(other). Pair again so Chrome follows \(hub)."
        }
    }

    private var chromeSection: some View {
        let hub = setup.usingLocal ? "This Mac" : (setup.activeRemoteHost.map(InboxActivity.displayHost) ?? "your Hub")
        let sync = setup.chromeSync
        return VStack(alignment: .leading, spacing: 10) {
            sectionHeader("Chrome", detail: "Pair the Foveo extension with the Hub above, in one click.")
            HStack(spacing: 12) {
                machineIcon("globe", active: sync == .sameHub)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Foveo for Chrome").fontWeight(.medium)
                    Text(Self.chromeStatus(sync, hub: hub))
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button(sync == .sameHub ? "Pair Again" : "Pair Chrome") { Task { await setup.pairBrowser() } }
                    .buttonStyle(StudioButton(primary: sync != .sameHub, small: true))
                    .disabled(!setup.connected)
                    .help("Opens a one-time pairing link for \(hub) in Chrome")
                Menu {
                    Button("Copy Pairing Link") { Task { await setup.copyPairLink() } }
                        .disabled(!setup.connected)
                    Button("Get the Extension") {
                        if Outside.allows("open-extension-link") {
                            NSWorkspace.shared.open(Self.extensionInstallURL)
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 24, height: 24)
                }
                .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
                .help("More Chrome options")
                .accessibilityLabel("More Chrome options")
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .studioCard()
        }
    }

    private var manualDisclosure: some View {
        DisclosureGroup(isExpanded: $setup.manualExpanded) {
            manual.padding(.top, 10).id("manual")
        } label: {
            Text("Connect to another Hub manually")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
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
            }.buttonStyle(.plain).font(.callout).foregroundStyle(FoveoTheme.secondary)
        }.padding(14).studioCard()
    }
}
