import SwiftUI

struct FoveoMark: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color(nsColor: RGBA.slate.ns))
            ForEach([0.72, 0.44], id: \.self) { scale in
                Circle().stroke(Color(nsColor: RGBA.sky.ns), lineWidth: 1.5).scaleEffect(scale)
            }
            Circle().fill(.white).scaleEffect(0.2)
        }
        .frame(width: 22, height: 22)
        .accessibilityHidden(true)
    }
}

struct BridgeSettingsView: View {
    @State var setup = BridgeSetup()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                FoveoMark().scaleEffect(1.55).frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Connect AI").font(.title2.bold())
                    Text("Choose where to send screenshots and notes.").foregroundStyle(.secondary)
                }
            }
            ScrollView {
                BridgeControls(setup: setup, welcome: false).padding(.horizontal, 3).padding(.bottom, 6)
            }
        }
        .padding(22)
    }
}

struct BridgeControls: View {
    @Bindable var setup: BridgeSetup
    let welcome: Bool
    @AppStorage(BridgeSettings.urlKey) private var savedAddress = BridgeSettings.defaultURL

    var body: some View {
        VStack(alignment: .leading, spacing: welcome ? 8 : 13) {
            Picker("AI inbox", selection: $setup.remote) {
                Text("This Mac").tag(false)
                Text("Remote machine").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            if setup.remote { remote } else { local }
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
            Button("Use This Mac") { Task { await setup.check(.save) } }.buttonStyle(.borderedProminent)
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
                VStack(alignment: .leading, spacing: 8) {
                    Text("AI apps").font(.headline)
                    LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 7) {
                        ForEach(setup.agents, id: \.self) { name in
                            Toggle(isOn: Binding(get: { setup.enabled.contains(name) },
                                                 set: { setup.toggle(name, on: $0) })) {
                                Text(name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .toggleStyle(.switch).controlSize(.small)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    .disabled(!setup.connected)
                }
            }
            Divider()
            HStack(spacing: 12) {
                Label("Chrome", systemImage: "globe")
                Spacer()
                Button("Pair Chrome Extension") { Task { await setup.pairChrome() } }
                    .buttonStyle(.borderedProminent).disabled(!setup.connected)
            }
            Text(setup.notice ?? "After sending a screenshot, paste the copied prompt into your AI chat.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var remote: some View {
        Text("Use the address and pairing code from the machine running Foveo. Screenshots and notes you send will go there.")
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
            Button("Connect") { Task { await setup.check(.save) } }.buttonStyle(.borderedProminent)
                .disabled(setup.address.isEmpty || (setup.useToken ? setup.token.isEmpty : PairLink.normalized(setup.code) == nil))
        }
        status
    }

    @ViewBuilder private var status: some View {
        if setup.checking {
            HStack { ProgressView().controlSize(.small); Text("Checking connection…") }
        } else if let message = setup.status {
            Label(message, systemImage: setup.connected ? "checkmark.circle.fill" : "info.circle")
                .foregroundStyle(setup.connected ? Color.green : .primary)
                .fixedSize(horizontal: false, vertical: true)
        } else if !setup.remote {
            Label("Checking inbox…", systemImage: "circle.dotted")
        }
    }
}
