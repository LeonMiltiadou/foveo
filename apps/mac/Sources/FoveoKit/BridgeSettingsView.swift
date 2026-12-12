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
                    Text("Connect AI").font(.title2.bold())
                    Text("Share screenshots with Claude Code, Cursor, Codex, Gemini or Windsurf.").foregroundStyle(.secondary)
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
    @State private var showingCommand = false
    @AppStorage(BridgeSettings.urlKey) private var savedAddress = BridgeSettings.defaultURL

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !setup.remote { local }
            if !welcome { Divider() }
            DisclosureGroup("Remote machine (Advanced)", isExpanded: $setup.remote) {
                remote.padding(.top, 6)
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
            if setup.agents.isEmpty && !setup.connected {
                Text("Open Claude Code, Cursor, Codex, Gemini or Windsurf on this Mac, then check again.")
                    .foregroundStyle(.secondary)
            } else if !setup.agents.isEmpty {
                Text("Found on this Mac · " + setup.agents.joined(separator: ", "))
                    .foregroundStyle(.secondary)
            }
            if setup.connected && !setup.usingLocal {
                Button("Use This Mac") { Task { await setup.check(.save) } }.buttonStyle(.borderedProminent)
            } else if !setup.connected && !setup.checking {
                if setup.rejectedLocalURL != nil {
                    Button("Use Automatic Setup on This Mac") { Task { await setup.check(.useAutomatic) } }
                        .help("Replace the saved local token only if automatic setup connects.")
                }
                Text("[Download the setup files](https://github.com/LeonMiltiadou/foveo/archive/refs/heads/main.zip) and unzip them. In Terminal, run the command in that folder with Node.js 22. Keep the folder and restart your AI app.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button {
                        Clipboard.write(string: BridgeSetup.command)
                        copied = true
                    } label: {
                        Label(copied ? "Command Copied" : "Copy Setup Command", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    Button("View Command") { showingCommand.toggle() }
                        .buttonStyle(.link)
                        .popover(isPresented: $showingCommand) {
                            Text(BridgeSetup.command).font(.system(.callout, design: .monospaced))
                                .textSelection(.enabled).fixedSize().padding()
                        }
                }
            }
            Text("Foveo saves screenshots in your AI inbox on this Mac and copies a one-line prompt to paste into chat.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var remote: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Your screenshots and notes go to the remote machine. Foveo copies a one-line prompt to paste into your AI chat.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Machine address (HTTPS)").fontWeight(.medium)
            TextField("https://ai.example.com", text: $setup.address)
                .accessibilityLabel("Machine address (HTTPS)")
                .onChange(of: setup.address) {
                    setup.token = ""
                    setup.status = nil
                    setup.connected = false
                }
            Text("Access token").fontWeight(.medium)
            SecureField(setup.connected ? "Saved in Keychain" : "Paste the token from your remote machine", text: $setup.token)
                .accessibilityLabel("Access token")
                .onChange(of: setup.token) {
                    if !setup.token.isEmpty { setup.status = nil; setup.connected = false }
                }
            HStack {
                Text("Foveo saves the token in Keychain.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Save & Connect") { Task { await setup.check(.save) } }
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
