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
        .background(SendAnchor(shots: shots, placement: placement, showing: $showing))
    }
}

// Keep the native popover anchored to the button while its content grows or shrinks.
private struct SendAnchor: NSViewRepresentable {
    let shots: [Shot]
    let placement: SendToAI.Placement
    @Binding var showing: Bool

    func makeCoordinator() -> SendPresentation { SendPresentation() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ anchor: NSView, context: Context) {
        let presentation = context.coordinator
        guard showing else {
            if presentation.popover.isShown { presentation.popover.close() }
            return
        }
        guard !presentation.popover.isShown, anchor.window != nil else { return }
        presentation.prepare(.init(shots: shots)) { showing = false }
        presentation.popover.show(relativeTo: anchor.bounds, of: anchor,
                                  preferredEdge: placement == .editor ? .minY : .maxY)
    }

    static func dismantleNSView(_ view: NSView, coordinator: SendPresentation) {
        coordinator.popover.close()
    }
}

@MainActor
final class SendPresentation: NSObject, NSPopoverDelegate {
    let popover = NSPopover()
    private var onClose: (() -> Void)?
    private var session: SendPopover.Session?

    func prepare(_ session: SendPopover.Session, onClose: @escaping () -> Void) {
        self.session = session
        self.onClose = onClose
        popover.delegate = self
        popover.behavior = .transient
        let content = SendPopover(session: session) { [weak self] in self?.popover.close() }
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { [weak self] size in
                guard let self, self.session === session, size != self.popover.contentSize else { return }
                self.popover.contentSize = size
            }
        let host = NSHostingController(rootView: content)
        popover.contentViewController = host
        popover.contentSize = host.view.fittingSize
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool { session?.sending != true }

    func popoverDidClose(_ notification: Notification) {
        session = nil
        popover.contentViewController = nil
        onClose?()
        onClose = nil
    }
}

struct SendPopover: View {
    private let dismiss: () -> Void
    @FocusState private var focused: Bool
    @State private var note = ""
    @ObservedObject var session: Session
    @State private var target: BridgeTarget?
    private var sending: Bool { session.sending }

    // Resolve pairing once, before the first layout. Freeze the selection for this presentation.
    final class Session: ObservableObject {
        let shots: [Shot]
        let client: BridgeClient?
        let setupMessage: String?
        @Published var sending = false
        @Published var targets: [BridgeTarget] = []
        @Published var errorMessage: String?
        @Published var success: String?

        init(shots: [Shot], connect: () throws -> BridgeClient = BridgeSettings.client) {
            self.shots = shots
            do {
                client = try connect()
                setupMessage = nil
            } catch {
                client = nil
                if case BridgeError.notPaired = error {
                    setupMessage = "Connect an AI agent to send screenshots straight into your chat."
                } else {
                    setupMessage = error.localizedDescription
                }
            }
        }
    }

    init(session: Session, dismiss: @escaping () -> Void = {}) {
        self.session = session
        self.dismiss = dismiss
    }

    private var shots: [Shot] { session.shots }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                FoveoMark()
                Text("Send to AI").font(.headline)
                Spacer()
                Text("\(shots.count) screenshot\(shots.count == 1 ? "" : "s")").foregroundStyle(.secondary)
            }
            if let success = session.success {
                Label(success, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if let message = session.setupMessage {
                Text(message).fixedSize(horizontal: false, vertical: true)
                if let error = session.errorMessage {
                    Text(error).foregroundStyle(.secondary)
                }
                settingsButton.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                HStack {
                    copyButton
                    Spacer()
                    cancelButton
                }
            } else {
                TextField("What should the agent focus on?", text: $note)
                    .textFieldStyle(.roundedBorder).focused($focused).onSubmit(send)
                    .disabled(sending)
                if !session.targets.isEmpty {
                    Picker("Target", selection: $target) {
                        Text("Copy prompt only").tag(BridgeTarget?.none)
                        ForEach(session.targets) { item in Text(item.name).tag(Optional(item)) }
                    }
                    .disabled(sending)
                }
                if let errorMessage = session.errorMessage {
                    Text(errorMessage).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        copyButton
                        settingsButton
                    }.controlSize(.small)
                }
                HStack {
                    if sending { ProgressView().controlSize(.small) }
                    Spacer()
                    cancelButton
                    Button("Send", action: send).keyboardShortcut(.defaultAction)
                }
                .disabled(sending)
            }
        }
        .padding(16).frame(width: 348)
        // Report the full ideal height to the popover even under its previous size proposal.
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { focused = session.client != nil }
        .task {
            guard let bridge = session.client else { return }
            do {
                session.targets = try await bridge.targets()
            } catch {
                if !Task.isCancelled && !sending && session.success == nil {
                    session.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private var settingsButton: some View {
        Button(session.setupMessage == nil ? "Open AI Bridge Settings" : "Connect AI Agent…") {
            dismiss()
            SettingsWindowController.showBridge()
        }
    }

    private var copyButton: some View {
        let title = shots.count > 1 ? "Copy Images" : "Copy Image"
        return Button(session.setupMessage == nil ? title : title + " Instead", action: copyImages)
    }

    private var cancelButton: some View {
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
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
        } catch { session.errorMessage = error.localizedDescription }
    }

    private func send() {
        guard !sending, session.success == nil, let bridge = session.client else { return }
        session.sending = true
        session.errorMessage = nil
        let inputs = shots.map(DesktopBatch.Input.init)
        let note = note, target = target
        Task {
            defer { session.sending = false }
            do {
                let batch = try await Task.detached(priority: .userInitiated) {
                    try DesktopBatch(inputs, note: note, target: target)
                }.value
                let result = try await bridge.send(batch)
                Clipboard.write(string: result.prompt)
                shots.forEach { Usage.used($0.url, how: "send-to-ai") }
                ActivityLog.record(.sendToAI, ["count": shots.count, "pins": batch.pins.count])
                if result.dispatched == true, let name = result.targetName ?? target?.name {
                    session.success = "Sent \(result.batchId) -> \(name)"
                } else if target != nil {
                    session.success = "Saved \(result.batchId) · Dispatch failed · Prompt copied"
                } else {
                    session.success = "Sent \(result.batchId) · Prompt copied"
                }
                try? await Task.sleep(for: .seconds(1.6))
                dismiss()
            } catch { session.errorMessage = error.localizedDescription }
        }
    }
}
