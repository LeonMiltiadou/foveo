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
    @State private var address = BridgeSettings.address
    @State private var token = ""
    @State private var reveal = false
    @State private var status: String?
    @State private var testing = false
    @State private var connected = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                FoveoMark().scaleEffect(1.55).frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text("AI Bridge").font(.title2.bold())
                    Text("Send screenshots and pin notes to your agent.").foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Bridge URL").fontWeight(.medium)
                    TextField(BridgeSettings.defaultURL, text: $address)
                        .accessibilityLabel("Bridge URL")
                    Text("Use localhost on this Mac or HTTPS for a remote bridge.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    Text("Pairing token").fontWeight(.medium)
                    HStack {
                        Group {
                            if reveal { TextField("Automatic on this Mac", text: $token) }
                            else { SecureField("Automatic on this Mac", text: $token) }
                        }
                        .accessibilityLabel("Pairing token")
                        Toggle("Show", isOn: $reveal).toggleStyle(.checkbox)
                    }
                    Text("Leave blank to use your local Foveo config. Manual tokens are saved in Keychain.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .textFieldStyle(.roundedBorder)
            .padding(16)
            .background(.background, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))
            .disabled(testing)
            HStack {
                Button("Test Connection") { test() }.disabled(testing)
                if testing { ProgressView().controlSize(.small) }
                Spacer()
                Button("Save") { _ = save() }.buttonStyle(.borderedProminent).disabled(testing)
            }
            if let status {
                Label(status, systemImage: connected ? "checkmark.circle.fill" : "info.circle")
                    .foregroundStyle(connected ? Color.green : .secondary)
                    .font(.callout)
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .onAppear { loadPairing() }
        .onChange(of: address) { loadPairing() }
        .onChange(of: token) { status = nil }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in reveal = false }
        .onDisappear { reveal = false }
    }

    private func loadPairing() {
        reveal = false
        status = nil
        token = ""
        guard !Outside.isInert, let url = try? BridgeClient.endpoint(address) else { return }
        do { token = try BridgeSettings.manualToken(for: url) }
        catch { connected = false; status = error.localizedDescription }
    }

    private func save() -> Bool {
        connected = false
        do {
            try BridgeSettings.save(url: BridgeClient.endpoint(address), token: token)
            reveal = false
            status = "Saved"
            return true
        } catch {
            status = error.localizedDescription
            return false
        }
    }

    private func test() {
        connected = false
        reveal = false
        testing = true
        status = nil
        Task {
            defer { testing = false }
            do {
                let client = try BridgeClient(url: BridgeClient.endpoint(address), manualToken: token)
                let count = try await client.testConnection()
                connected = true
                status = count == 0 ? "Connected" : "Connected · \(count) live target\(count == 1 ? "" : "s")"
            } catch {
                status = error.localizedDescription
            }
        }
    }
}
