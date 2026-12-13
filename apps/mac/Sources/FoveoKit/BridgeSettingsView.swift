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

    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: welcome ? 8 : 14) {
            Picker("Destination", selection: $setup.remote) {
                Text("This Mac").tag(false)
                Text("Remote Machine").tag(true)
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
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: welcome ? 3 : 2), spacing: 7) {
                    ForEach(setup.agents, id: \.self) { name in
                        Toggle(isOn: Binding(get: { setup.enabled.contains(name) },
                                             set: { setup.toggle(name, on: $0) })) {
                            Text(name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .toggleStyle(.switch).controlSize(.small)
                        .padding(.horizontal, welcome ? 7 : 12).frame(height: welcome ? 32 : 42)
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
        VStack(alignment: .leading, spacing: welcome ? 5 : 8) {
            Text("1. Enter the other machine’s address & get a code").font(.headline)
            HStack {
                Text("Machine address")
                TextField("https://your-host:8448", text: $setup.address)
                    .accessibilityLabel("Machine address")
                    .onChange(of: setup.address) {
                        copied = false
                        setup.token = ""
                        setup.code = ""
                        if setup.address != setup.saved { setup.status = nil; setup.connected = false }
                    }
            }
            Text("Run this on the other machine to generate a 5-minute code and link:")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Text(verbatim: setup.pairCommand).font(.system(size: 12, design: .monospaced))
                    .lineLimit(welcome ? 3 : nil).textSelection(.enabled).help(setup.pairCommand)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(setup.pairCommand, forType: .string)
                }
                .buttonStyle(StudioButton(small: true))
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled { copied = false }
                }
            }.padding(9).studioCard(radius: 8)
        }.textFieldStyle(.roundedBorder)
        Divider()
        VStack(alignment: .leading, spacing: welcome ? 5 : 8) {
            Text("2. Connect").font(.headline)
            if !setup.useToken {
                Text("Click the foveo://pair link it prints, or enter the 6-character code:")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                if setup.useToken {
                    Text("Access token")
                    SecureField("Paste your token", text: $setup.token).accessibilityLabel("Access token")
                } else {
                    Text("Pairing code")
                    TextField("F7K-29M", text: $setup.code).font(.system(.body, design: .monospaced))
                        .accessibilityLabel("Six-character pairing code").frame(width: 112)
                    Text("Valid for 5 min").font(.callout).foregroundStyle(.secondary)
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
                Label(message, systemImage: "info.circle").lineLimit(welcome ? 2 : nil).help(message)
            }
        } else if !setup.remote {
            Label("Checking inbox…", systemImage: "circle.dotted")
        }
    }
}
