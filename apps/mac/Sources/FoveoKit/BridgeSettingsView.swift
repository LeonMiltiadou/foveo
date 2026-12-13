import SwiftUI

struct BridgeSettingsView: View {
    @State var setup = BridgeSetup()

    var body: some View {
        ScrollView {
            BridgeControls(setup: setup).padding(20)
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
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Nearby & Tailscale Machines").font(.headline)
                Spacer()
                Button { refreshID += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Look again").accessibilityLabel("Refresh machines")
            }
            if setup.discovery.machines.isEmpty {
                Text("No machines found yet. You can also enter an HTTPS address.")
                    .foregroundStyle(.secondary).font(.callout)
            }
            ForEach(setup.discovery.machines) { machine in
                Button {
                    setup.useToken = false
                    setup.address = machine.address.absoluteString
                    codeFocused = true
                } label: {
                    HStack {
                        Label(machine.title, systemImage: "desktopcomputer").fontWeight(.medium)
                        Spacer()
                        Image(systemName: setup.address == machine.address.absoluteString ? "checkmark.circle.fill" : "chevron.right")
                            .foregroundStyle(FoveoTheme.ink)
                    }.padding(12).studioCard(radius: 9).contentShape(Rectangle())
                }.buttonStyle(.plain).help(machine.address.absoluteString)
            }
            Divider().padding(.vertical, 4)
            HStack {
                Text("Machine address")
                TextField("https://your-machine.ts.net", text: $setup.address)
                    .accessibilityLabel("Machine address")
                    .onChange(of: setup.address) {
                        setup.token = ""
                        setup.code = ""
                        if setup.address != setup.saved { setup.status = nil; setup.connected = false }
                    }
            }
        }.textFieldStyle(.roundedBorder)
            .task(id: refreshID) { await setup.discovery.run() }
        Divider()
        VStack(alignment: .leading, spacing: 8) {
            Text("Pair this machine").font(.headline)
            if !setup.useToken {
                Text("Ask your AI for a Foveo pairing link. Open the foveo://pair link in chat or enter its six-character code.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                if setup.useToken {
                    Text("Access token")
                    SecureField("Paste your token", text: $setup.token).accessibilityLabel("Access token")
                } else {
                    Text("Pairing code")
                    TextField("ABC-234", text: $setup.code).focused($codeFocused).font(.system(.body, design: .monospaced))
                        .accessibilityLabel("Six-character pairing code").frame(width: 112)
                    Spacer()
                }
                Button("Connect") { Task { await setup.check(.save) } }
                    .buttonStyle(StudioButton(primary: true, small: true))
                    .disabled(setup.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              (setup.useToken ? setup.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                              : PairLink.normalized(setup.code) == nil))
            }
            .textFieldStyle(.roundedBorder)
            .onChange(of: setup.code + setup.token) {
                if !setup.code.isEmpty || !setup.token.isEmpty { setup.status = nil; setup.connected = false }
            }
            Button(setup.useToken ? "Use a pairing code" : "Use a token instead") {
                setup.useToken.toggle()
                setup.code = ""
                setup.token = ""
                setup.status = nil
            }.buttonStyle(.link).font(.callout)
            status
        }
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
