import SwiftUI

struct BridgeSettingsView: View {
    @State var setup = BridgeSetup()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Send captures to").font(.headline)
                Spacer()
                Picker("Destination", selection: $setup.remote) {
                    Text("This Mac").tag(false)
                    Text("Remote Machine").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 260)
            }
            .padding(.top, 16).padding(.bottom, 14)
            .disabled(setup.checking)
            Hairline()
            ScrollViewReader { scroll in
                ScrollView {
                    BridgeControls(setup: setup).padding(.top, 14).padding(.bottom, 22).padding(.horizontal, 1)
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
}

struct BridgeControls: View {
    @Bindable var setup: BridgeSetup
    @AppStorage(BridgeSettings.urlKey) private var savedAddress = BridgeSettings.defaultURL

    @State private var refreshID = 0
    @FocusState private var codeFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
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
            setup.destinationChanged(BridgeSettings.address)
        }
        .onChange(of: savedAddress, initial: true) {
            guard !Outside.isInert, savedAddress != setup.saved else { return }
            setup.destinationChanged(savedAddress)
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
            }.padding(12).studioCard()
        }
        HStack {
            status
            Spacer()
            Button { Task { await setup.refresh() } } label: {
                Image(systemName: "arrow.clockwise").foregroundStyle(.secondary).frame(width: 28, height: 28)
            }.buttonStyle(QuietButton()).help("Refresh connection and apps").accessibilityLabel("Refresh")
        }
        if setup.rejectedLocalURL != nil {
            Button("Use Automatic Setup on This Mac") { Task { await setup.check(.useAutomatic) } }
                .buttonStyle(StudioButton(small: true))
        } else if !setup.usingLocal || setup.saved == BridgeSettings.defaultURL {
            if setup.agents.isEmpty {
                Text("Open your AI app once, then refresh to find it here.").font(.callout).foregroundStyle(.secondary)
                    .padding(16).frame(maxWidth: .infinity, alignment: .leading).studioCard()
            } else {
                VStack(spacing: 0) {
                    ForEach(setup.agents, id: \.self) { name in
                        if name != setup.agents.first { Hairline() }
                        HStack(spacing: 12) {
                            Text(name).fontWeight(.medium)
                            Spacer()
                            if let message = setup.agentStatus(name) {
                                if message == "Connected" {
                                    StatusLabel(title: message)
                                } else {
                                    Text(message).font(.callout).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Toggle(name, isOn: Binding(get: { setup.enabled.contains(name) },
                                                       set: { setup.toggle(name, on: $0) }))
                                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                        }.padding(.vertical, 12)
                    }
                }.padding(.horizontal, 16).studioCard()
                .disabled(!setup.connected)
            }
            HStack(spacing: 12) {
                Label("Chrome extension", systemImage: "globe").font(.body.weight(.medium))
                Spacer()
                Button("Pair Chrome") { Task { await setup.pairChrome() } }
                    .buttonStyle(StudioButton(small: true)).disabled(!setup.connected)
            }.padding(.horizontal, 16).padding(.vertical, 12).studioCard()
            if let notice = setup.notice {
                Text(notice).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var remote: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Nearby & Tailscale").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button { refreshID += 1 } label: {
                    Image(systemName: "arrow.clockwise").foregroundStyle(.secondary).frame(width: 28, height: 28)
                }.buttonStyle(QuietButton()).help("Look again").accessibilityLabel("Refresh machines")
            }
            if let host = setup.connectedHost {
                HStack(spacing: 10) {
                    Circle().fill(FoveoTheme.ready).frame(width: 6, height: 6)
                    Text("Connected to \(InboxActivity.displayHost(host))").fontWeight(.semibold)
                        .lineLimit(1).truncationMode(.middle).help(host)
                    Spacer()
                    Button("Switch to This Mac") { Task { await setup.switchToMac() } }
                        .buttonStyle(StudioButton(small: true))
                }.padding(14).studioCard()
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

        Hairline()
        DisclosureGroup(isExpanded: $setup.manualExpanded) {
            manual.padding(.top, 10).padding(.bottom, 14).id("manual")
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
                    .frame(width: 38, height: 38).background(FoveoTheme.panel, in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 3) {
                    Text(machine.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(machine.network).font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if setup.connecting == machine.id {
                    ProgressView().controlSize(.small)
                    Text("Connecting…").foregroundStyle(.secondary)
                } else {
                    Text("Connect").font(.callout.weight(.semibold)).fixedSize()
                        .padding(.horizontal, 14).frame(height: 30)
                        .foregroundStyle(machine.canConnectDirectly ? FoveoTheme.onInk : FoveoTheme.ink)
                        .background(machine.canConnectDirectly ? FoveoTheme.ink : FoveoTheme.inset,
                                    in: RoundedRectangle(cornerRadius: 8))
                }
            }.padding(.horizontal, 14).padding(.vertical, 12).studioCard().contentShape(Rectangle())
        }
        .buttonStyle(QuietButton()).help(machine.address.absoluteString)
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
            }.buttonStyle(.plain).font(.callout).foregroundStyle(FoveoTheme.accent)
        }.padding(14).studioCard()
    }

    @ViewBuilder private var status: some View {
        if setup.checking {
            HStack { ProgressView().controlSize(.small); Text("Checking connection…") }
        } else if let message = setup.status {
            if setup.connected {
                StatusLabel(title: message).help(message)
            } else {
                Label(message, systemImage: "info.circle").help(message)
            }
        } else if !setup.remote {
            Label("Checking inbox…", systemImage: "circle.dotted")
        }
    }
}
