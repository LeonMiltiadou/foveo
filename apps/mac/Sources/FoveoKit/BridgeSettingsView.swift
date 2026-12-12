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
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                FoveoMark().scaleEffect(1.55).frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text("AI Bridge").font(.title2.bold())
                    Text("Send screenshots and pin notes to your agent.").foregroundStyle(.secondary)
                }
            }
            BridgeControls(setup: setup, welcome: false)
            Spacer(minLength: 0)
        }
        .padding(24)
    }
}

struct BridgeControls: View {
    @Bindable var setup: BridgeSetup
    let welcome: Bool
    @State private var copied = false
    @AppStorage(BridgeSettings.urlKey) private var savedAddress = BridgeSettings.defaultURL

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if welcome {
                if !setup.remote { local }
                DisclosureGroup("Use a remote bridge", isExpanded: $setup.remote) {
                    remote.padding(.top, 8)
                }
            } else {
                Picker("Connection", selection: $setup.remote) {
                    Text("This Mac (Automatic)").tag(false)
                    Text("Remote Bridge (HTTPS)").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented)
                Group {
                    if setup.remote { remote } else { local }
                }
                .padding(16)
                .background(.background, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))
            }
        }
        .disabled(setup.checking)
        .task(id: setup.remote) { await setup.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if setup.token.isEmpty { Task { await setup.refresh() } }
        }
        .onChange(of: savedAddress, initial: true) {
            guard !Outside.isInert, savedAddress != setup.saved else { return }
            setup.load(savedAddress)
            Task { await setup.refresh() }
        }
        .onDisappear { setup.token = "" }
    }

    private var local: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                status
                Spacer()
                Button(welcome ? "Check Again" : "Refresh") { Task { await setup.refresh() } }
            }
            Text(setup.agents.isEmpty ? "No local agents detected" : "Found " + setup.agents.joined(separator: ", "))
                .foregroundStyle(.secondary).font(.callout)
            if setup.connected {
                if setup.usingLocal {
                    Text("Choose Send to AI on a screenshot, then paste the copied prompt into chat.")
                } else {
                    Button("Use This Mac") { Task { await setup.check(save: true) } }.buttonStyle(.borderedProminent)
                }
            } else {
                Text("[Download Foveo source](https://github.com/LeonMiltiadou/foveo/archive/refs/heads/main.zip) and unzip it. Keep the folder and run these commands there in Terminal with Node.js 22. Then restart your agent.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Text(BridgeSetup.command).font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
                    Spacer(minLength: 0)
                    Button {
                        Clipboard.write(string: BridgeSetup.command)
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .labelStyle(.iconOnly).help(copied ? "Copied" : "Copy setup command")
                    .accessibilityLabel(copied ? "Copied" : "Copy setup command")
                }
                .padding(10).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private var remote: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Bridge URL").fontWeight(.medium)
            TextField("https://bridge.example.com", text: $setup.address)
                .accessibilityLabel("Bridge URL")
                .onChange(of: setup.address) {
                    setup.token = ""
                    setup.status = nil
                    setup.connected = false
                }
            Text("Pairing token").fontWeight(.medium)
            SecureField(setup.connected ? "Saved in Keychain" : "Paste your pairing token", text: $setup.token)
                .accessibilityLabel("Pairing token")
                .onChange(of: setup.token) {
                    if !setup.token.isEmpty { setup.status = nil; setup.connected = false }
                }
            HStack {
                Text("Saved in Keychain after a successful check.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Save & Connect") { Task { await setup.check(save: true) } }
                    .buttonStyle(.borderedProminent).disabled(setup.address.isEmpty)
            }
            status
        }
        .textFieldStyle(.roundedBorder)
    }

    @ViewBuilder private var status: some View {
        if setup.checking {
            HStack { ProgressView().controlSize(.small); Text("Checking connection…") }
        } else if let message = setup.status {
            Label(message, systemImage: setup.connected ? "checkmark.circle.fill" : "info.circle")
                .foregroundStyle(setup.connected ? Color.green : .primary)
                .fixedSize(horizontal: false, vertical: true)
        } else if !setup.remote {
            Label("Not connected yet", systemImage: "circle.dotted")
        }
    }
}
