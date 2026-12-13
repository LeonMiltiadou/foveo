import SwiftUI

struct BridgeSettingsView: View {
    @State var setup = BridgeSetup()

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                BridgeControls(setup: setup).padding(20)
            }
            .task(id: setup.remote && setup.manualExpanded) {
                guard setup.remote, setup.manualExpanded else { return }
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
        VStack(alignment: .leading, spacing: 14) {
            Picker("Destination", selection: $setup.remote) {
                Text("This Mac").tag(false)
                Text("Remote Machine").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            if setup.remote { remote } else { local }
        }
        .disabled(setup.checking)
        .task(id: setup.remote) {
            await setup.refresh()
            if !setup.remote { await setup.followHandshakes() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if setup.token.isEmpty && setup.code.isEmpty { Task { await setup.refresh() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .bridgePaired)) { _ in
            guard !setup.checking else { return }
            setup.load(BridgeSettings.address)
            Task { await setup.refresh() }
        }
        .onChange(of: savedAddress, initial: true) {
            guard !Outside.isInert, savedAddress != setup.saved else { return }
            setup.load(savedAddress)
            Task { await setup.refresh() }
        }
        .onDisappear { setup.token = ""; setup.code = "" }
    }

    @ViewBuilder private var local: some View {
        if !setup.usingLocal {
            HStack {
                Text("Currently connected to \(URL(string: setup.saved)?.host ?? setup.saved)")
                    .lineLimit(1).truncationMode(.middle).help(setup.saved)
                Spacer()
                Button("Switch to This Mac") { Task { await setup.check(.save) } }
                    .buttonStyle(StudioButton(primary: true, small: true))
            }.padding(8).studioCard(radius: 9, fill: FoveoTheme.cyan.opacity(0.12))
        }
        HStack {
            status
            if setup.connected && (!setup.usingLocal || setup.saved == BridgeSettings.defaultURL) {
                Text("Built-in inbox · No token needed").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button { Task { await setup.refresh() } } label: {
                Image(systemName: "arrow.clockwise")
            }.buttonStyle(.borderless).help("Refresh connection and apps").accessibilityLabel("Refresh")
        }
        if setup.rejectedLocalURL != nil {
            Button("Use Automatic Setup on This Mac") { Task { await setup.check(.useAutomatic) } }
        } else if !setup.usingLocal || setup.saved == BridgeSettings.defaultURL {
            if setup.agents.isEmpty {
                Text("Open your AI app once, then refresh to find it here.").foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 2), spacing: 7) {
                    ForEach(setup.agents, id: \.self) { name in
                        Toggle(isOn: Binding(get: { setup.enabled.contains(name) },
                                             set: { setup.toggle(name, on: $0) })) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(name).fontWeight(.medium)
                                if let message = setup.agentStatus(name) {
                                    Text(message).font(.caption).foregroundStyle(message == "Connected"
                                        ? Color(nsColor: .systemGreen) : .secondary).fixedSize(horizontal: false, vertical: true)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .toggleStyle(.switch).controlSize(.small)
                        .padding(.horizontal, 10).frame(minHeight: 54)
                        .studioCard(radius: 9, fill: setup.enabled.contains(name)
                                ? FoveoTheme.cyan.opacity(0.13) : Color.primary.opacity(0.045))
                    }
                }
                .disabled(!setup.connected)
            }
            Divider()
            HStack(spacing: 12) {
                Label("Chrome extension", systemImage: "globe").font(.headline)
                Spacer()
                Button("Pair Chrome") { Task { await setup.pairChrome() } }
                    .buttonStyle(StudioButton(primary: true, small: true)).disabled(!setup.connected)
            }
            Text(setup.notice ?? "After sending, paste the copied prompt into your AI chat.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var remote: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Nearby & Tailscale Machines").font(.headline)
                Spacer()
                Button { refreshID += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Look again").accessibilityLabel("Refresh machines")
            }
            if let host = setup.connectedHost {
                HStack(spacing: 10) {
                    Circle().fill(.green).frame(width: 8, height: 8)
                    Text("Connected to \(InboxActivity.displayHost(host))").fontWeight(.semibold)
                        .lineLimit(1).truncationMode(.middle).help(host)
                    Spacer()
                    Button("Switch to This Mac") { Task { await setup.switchToMac() } }
                        .buttonStyle(StudioButton(small: true))
                }.padding(14).studioCard(fill: .green.opacity(0.1))
            } else if setup.discovery.machines.isEmpty {
                if setup.discovery.searching || (setup.checking && !setup.manualExpanded) {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(setup.checking ? "Checking connection…" : "Looking for machines…")
                    }.foregroundStyle(.secondary)
                } else {
                    Text("No machines found. Check that the other machine is online or enter its address below.")
                        .foregroundStyle(.secondary).font(.callout)
                }
            }
            ForEach(setup.discovery.machines.filter { $0.id != setup.connectedHost }) { machine in
                machineRow(machine)
            }
            if let message = setup.status, !setup.checking {
                Label(message, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
            }
        }.task(id: refreshID) { await setup.discovery.run() }

        Divider()
        DisclosureGroup(isExpanded: $setup.manualExpanded) {
            manual.padding(.top, 10).id("manual")
        } label: {
            Text("Connect another way").fontWeight(.medium)
        }
        .onChange(of: setup.manualHint) {
            if setup.manualHint != nil { codeFocused = true }
        }
    }

    private func machineRow(_ machine: NearbyMachine) -> some View {
        Button {
            Task { await setup.connect(machine) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "desktopcomputer").font(.title2).foregroundStyle(FoveoTheme.ink)
                    .frame(width: 38, height: 38).background(FoveoTheme.cyan.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 3) {
                    Text(machine.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(machine.network).font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if setup.connecting == machine.id {
                    ProgressView().controlSize(.small)
                    Text("Connecting…").foregroundStyle(.secondary)
                } else {
                    Text("Connect").fontWeight(.semibold).fixedSize()
                        .padding(.horizontal, 16).frame(height: 35)
                        .foregroundStyle(machine.canConnectDirectly ? FoveoTheme.canvas : Color.primary)
                        .background(machine.canConnectDirectly ? FoveoTheme.cyan : Color.primary.opacity(0.09), in: Capsule())
                }
            }.padding(14).studioCard().contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(machine.address.absoluteString)
        .accessibilityLabel(setup.connecting == machine.id ? "Connecting to \(machine.name)" : "Connect to \(machine.name)")
    }

    private var manual: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !setup.useToken {
                Text(setup.manualHint ?? "Open a pairing link from your AI chat or enter the machine address and 6-character code.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                GridRow {
                    Text("Machine address")
                    TextField("https://your-machine.ts.net", text: Binding(get: { setup.address }, set: setup.editAddress))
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
                        Button("Connect") { Task { await setup.check(.save) } }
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
            }.buttonStyle(.link).font(.callout)
        }.padding(14).studioCard()
    }

    @ViewBuilder private var status: some View {
        if setup.checking {
            HStack { ProgressView().controlSize(.small); Text("Checking connection…") }
        } else if let message = setup.status {
            if setup.connected {
                StatusPill(title: message).help(message)
            } else {
                Label(message, systemImage: "info.circle").help(message)
            }
        } else if !setup.remote {
            Label("Checking inbox…", systemImage: "circle.dotted")
        }
    }
}
