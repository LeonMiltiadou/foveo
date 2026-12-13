import SwiftUI

struct BridgeSettingsView: View {
    @State var setup = BridgeSetup()

    var body: some View {
        ScrollView {
            BridgeControls(setup: setup, welcome: false).padding(20)
        }
    }
}

struct BridgeControls: View {
    @Bindable var setup: BridgeSetup
    let welcome: Bool
    @AppStorage(BridgeSettings.urlKey) private var savedAddress = BridgeSettings.defaultURL

    var body: some View {
        VStack(alignment: .leading, spacing: welcome ? 10 : 16) {
            if !setup.remote { local; Divider() }
            DisclosureGroup("Connect a remote machine", isExpanded: $setup.remote) {
                VStack(alignment: .leading, spacing: 10) { remote }.padding(.top, 8)
            }.fontWeight(.medium)
            if setup.remote && !setup.usingLocal {
                Button("Use This Mac") {
                    setup.remote = false
                    Task { await setup.check(.save) }
                }
            }
        }
        .disabled(setup.checking)
        .task(id: setup.remote) { await setup.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if setup.token.isEmpty && setup.code.isEmpty { Task { await setup.refresh() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .bridgePaired)) { _ in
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
            Text("Keep new screenshots and notes on this Mac. Your remote inbox will stay on the other machine.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Use This Mac") { Task { await setup.check(.save) } }.buttonStyle(StudioButton(primary: true, small: true))
            if setup.checking || setup.status != nil { status }
        } else {
            HStack {
                status
                Spacer()
                Button { Task { await setup.refresh() } } label: {
                    Image(systemName: "arrow.clockwise")
                }.buttonStyle(.borderless).help("Refresh connection and apps").accessibilityLabel("Refresh")
            }
        }
        if setup.rejectedLocalURL != nil {
            Button("Use Automatic Setup on This Mac") { Task { await setup.check(.useAutomatic) } }
        } else if setup.usingLocal && setup.saved == BridgeSettings.defaultURL {
            if setup.agents.isEmpty {
                Text("Open your AI app once, then refresh to find it here.").foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 7) {
                    ForEach(setup.agents, id: \.self) { name in
                        Toggle(isOn: Binding(get: { setup.enabled.contains(name) },
                                             set: { setup.toggle(name, on: $0) })) {
                            Text(name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .toggleStyle(.switch).controlSize(.small)
                        .padding(.horizontal, 12).frame(height: welcome ? 36 : 42)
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
        Text("Open the foveo://pair link on this Mac or enter the address and code below. Captures you send will go to that machine.")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        VStack(alignment: .leading, spacing: 6) {
            Text("Machine address").fontWeight(.medium)
            TextField("https://ai.example.com", text: $setup.address).accessibilityLabel("Machine address")
                .onChange(of: setup.address) {
                    setup.token = ""
                    setup.code = ""
                    if setup.address != setup.saved { setup.status = nil; setup.connected = false }
                }
        }.textFieldStyle(.roundedBorder)
        VStack(alignment: .leading, spacing: 6) {
            if setup.useToken {
                Text("Access token").fontWeight(.medium)
                SecureField("Paste your token", text: $setup.token).accessibilityLabel("Access token")
            } else {
                Text("Pairing code").fontWeight(.medium)
                HStack {
                    TextField("F7K-29M", text: $setup.code).font(.system(.body, design: .monospaced))
                        .accessibilityLabel("Six-character pairing code").frame(width: 126)
                    Text("Six characters · Valid for five minutes").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .textFieldStyle(.roundedBorder)
        .onChange(of: setup.code + setup.token) {
            if !setup.code.isEmpty || !setup.token.isEmpty { setup.status = nil; setup.connected = false }
        }
        HStack {
            Button(setup.useToken ? "Use a pairing code" : "Use a token instead") {
                setup.useToken.toggle()
                setup.code = ""
                setup.token = ""
                setup.status = nil
            }.buttonStyle(.link)
            Spacer()
            Button("Connect") { Task { await setup.check(.save) } }.buttonStyle(StudioButton(primary: true, small: true))
                .disabled(setup.address.isEmpty || (setup.useToken ? setup.token.isEmpty : PairLink.normalized(setup.code) == nil))
        }
        status
    }

    @ViewBuilder private var status: some View {
        if setup.checking {
            HStack { ProgressView().controlSize(.small); Text("Checking connection…") }
        } else if let message = setup.status {
            if setup.connected {
                StatusPill(title: message).help(message)
            } else {
                Label(message, systemImage: "info.circle").lineLimit(welcome ? 2 : nil).help(message)
            }
        } else if !setup.remote {
            Label("Checking inbox…", systemImage: "circle.dotted")
        }
    }
}
