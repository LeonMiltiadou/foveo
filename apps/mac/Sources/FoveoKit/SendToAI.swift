import SwiftUI

struct SendToAI: View {
    enum Placement { case card, header, editor }

    let shots: [Shot]
    let placement: Placement
    @Binding var showing: Bool
    private var title: String { placement == .header ? "Send All to AI" : "Send to AI" }

    var body: some View {
        Button {
            guard Outside.allows("send-to-ai") else { return }
            showing = true
        } label: {
            HStack(spacing: 5) {
                if placement != .header { FoveoMark() }
                Text(title).font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(Color(nsColor: RGBA.white.ns))
            .padding(.leading, placement == .header ? 10 : 4)
            .padding(.trailing, 10)
            .frame(height: placement == .card ? Layout.pillH : 24)
            .background(Color(nsColor: RGBA.slate.ns), in: Capsule())
            .overlay(Capsule().strokeBorder(Color(nsColor: RGBA.sky.ns).opacity(0.65)))
            .fixedSize()
        }
        .buttonStyle(.plain)
        .help(title)
        .popover(isPresented: $showing) {
            SendPopover(shots: shots)
        }
    }
}

struct SendPopover: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var note = ""
    @State private var targets: [BridgeTarget] = []
    @State private var target: BridgeTarget?
    @State private var client: BridgeClient?
    @State private var sending = false
    @State private var errorMessage: String?
    @State private var success: String?
    @State private var shots: [Shot]

    // Freeze the selection while the popover is open. A new capture must not join an existing send.
    init(shots: [Shot]) { _shots = State(initialValue: shots) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                FoveoMark()
                Text("Send to AI").font(.headline)
                Spacer()
                Text("\(shots.count) screenshot\(shots.count == 1 ? "" : "s")").foregroundStyle(.secondary)
            }
            if let success {
                Label(success, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                TextField("What should the agent focus on?", text: $note)
                    .textFieldStyle(.roundedBorder).focused($focused).onSubmit(send)
                    .disabled(sending)
                if !targets.isEmpty {
                    Picker("Target", selection: $target) {
                        Text("Copy prompt only").tag(BridgeTarget?.none)
                        ForEach(targets) { item in Text(item.name).tag(Optional(item)) }
                    }
                    .disabled(sending)
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button(shots.count > 1 ? "Copy Images" : "Copy Image", action: copyImages)
                        Button("Open AI Bridge Settings") {
                            dismiss()
                            SettingsWindowController.showBridge()
                        }
                    }.controlSize(.small)
                }
                HStack {
                    if sending { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Send", action: send).keyboardShortcut(.defaultAction)
                }
                .disabled(sending)
            }
        }
        .padding(16).frame(width: 348)
        .interactiveDismissDisabled(sending)
        .onAppear { focused = true }
        .task {
            do {
                let bridge = try BridgeSettings.client()
                client = bridge
                targets = try await bridge.targets()
            } catch {
                if !sending && success == nil { errorMessage = error.localizedDescription }
            }
        }
    }

    private func copyImages() {
        do {
            var pins: [DesktopBatch.Pin] = []
            let items = try shots.enumerated().map { index, shot in
                let image = try DesktopBatch.render(.init(shot), index: index, pins: &pins)
                return NSImage(cgImage: image, size: .zero)
            }
            Clipboard.board.clearContents()
            guard Clipboard.board.writeObjects(items) else { throw BridgeError.image }
            shots.forEach { Usage.used($0.url, how: "copy") }
            dismiss()
        } catch { errorMessage = error.localizedDescription }
    }

    private func send() {
        guard !sending, success == nil else { return }
        sending = true
        errorMessage = nil
        let inputs = shots.map(DesktopBatch.Input.init)
        let note = note, target = target
        Task {
            defer { sending = false }
            do {
                let bridge = try client ?? BridgeSettings.client()
                let batch = try await Task.detached(priority: .userInitiated) {
                    try DesktopBatch(inputs, note: note, target: target)
                }.value
                let result = try await bridge.send(batch)
                Clipboard.write(string: result.prompt)
                shots.forEach { Usage.used($0.url, how: "send-to-ai") }
                ActivityLog.record(.sendToAI, ["count": shots.count, "pins": batch.pins.count])
                if result.dispatched == true, let name = result.targetName ?? target?.name {
                    success = "Sent \(result.batchId) -> \(name)"
                } else if target != nil {
                    success = "Saved \(result.batchId) · Dispatch failed · Prompt copied"
                } else {
                    success = "Sent \(result.batchId) · Prompt copied"
                }
                try? await Task.sleep(for: .seconds(1.6))
                dismiss()
            } catch { errorMessage = error.localizedDescription }
        }
    }
}
