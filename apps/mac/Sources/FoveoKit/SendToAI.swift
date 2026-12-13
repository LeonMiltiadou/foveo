import SwiftUI

struct SendToAI: View {
    enum Placement { case card, header, editor, library }

    let shots: () -> [Shot]
    let placement: Placement
    @Binding var showing: Bool

    init(shots: @autoclosure @escaping () -> [Shot], placement: Placement, showing: Binding<Bool>) {
        self.shots = shots
        self.placement = placement
        _showing = showing
    }

    var body: some View {
        let title = placement == .header ? "Send All to AI" : "Send to AI"
        Button {
            guard Outside.allows("send-to-ai") else { return }
            showing = true
        } label: {
            HStack(spacing: 5) {
                if placement != .header { Image(systemName: "paperplane.fill") }
                Text(title)
                if placement == .editor { Text("⌘↩").opacity(0.7) }
            }
        }
        .buttonStyle(StudioButton(primary: true, small: true))
        .keyboardShortcut(placement == .editor ? KeyboardShortcut(.return, modifiers: .command) : nil)
        .help(title)
        .background(SendAnchor(shots: shots, placement: placement, showing: $showing))
    }
}

// Keep the native popover anchored to the button while its content grows or shrinks.
private struct SendAnchor: NSViewRepresentable {
    let shots: () -> [Shot]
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
        guard !presentation.popover.isShown, anchor.window != nil, Outside.allows("send-to-ai") else { return }
        presentation.prepare(.init(shots: shots())) { showing = false }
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
        popover.appearance = NSAppearance(named: .darkAqua)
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
    private var sending: Bool { session.sending }

    // Resolve pairing once, before the first layout. Freeze the selection for this presentation.
    @MainActor final class Session: ObservableObject {
        let shots: [Shot]
        let client: BridgeClient?
        let pinCount: Int
        enum State {
            case checking
            case needsSetup(String)
            case connected([BridgeTarget])
            case sent(String)
        }

        @Published var state: State
        @Published var target: BridgeTarget?
        @Published var sending = false
        @Published var errorMessage: String?

        var canSend: Bool {
            if case .connected = state { return !sending }
            return false
        }

        init(shots: [Shot], connect: () throws -> BridgeClient = BridgeSettings.client) {
            self.shots = shots
            pinCount = shots.reduce(0) { total, shot in
                let edits = EditorWindowController.currentModel(for: shot)?.markup ?? Markup.load(for: shot.url)
                return total + (edits?.pins.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count ?? 0)
            }
            do {
                client = try connect()
                state = .checking
            } catch {
                client = nil
                if case BridgeError.notPaired = error {
                    state = .needsSetup("Connect an AI app to send screenshots and notes. You can also paste the image into any chat.")
                } else {
                    state = .needsSetup(error.localizedDescription)
                }
            }
        }

        func sendFailed(_ error: Error) {
            switch error as? BridgeError {
            case .unauthorized, .unreachable, .notPaired, .rejected:
                state = .needsSetup(error.localizedDescription)
            default:
                errorMessage = error.localizedDescription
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
            switch session.state {
            case .sent(let message):
                Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .checking:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Checking your AI connection…")
                    Spacer()
                    cancelButton
                }
            case .needsSetup(let message):
                Text(message).foregroundStyle(.secondary).padding(12).studioCard(fill: FoveoTheme.panel)
                if let error = session.errorMessage { Text(error).foregroundStyle(.secondary) }
                HStack {
                    Button("Connect AI…") {
                        dismiss()
                        SettingsWindowController.showBridge()
                    }.buttonStyle(StudioButton(primary: true, small: true)).keyboardShortcut(.defaultAction)
                    Button(shots.count > 1 ? "Copy Images Instead" : "Copy Image Instead", action: copyImages)
                        .buttonStyle(StudioButton(small: true))
                    Spacer()
                }
                HStack { Spacer(); cancelButton }
            case .connected(let targets):
                if session.pinCount > 0 {
                    Label("\(session.pinCount) pin note\(session.pinCount == 1 ? "" : "s") attached",
                          systemImage: "list.number").foregroundStyle(FoveoTheme.cyan).monospacedDigit()
                }
                if !targets.isEmpty {
                    Picker("Send to", selection: $session.target) {
                        Text("AI inbox + copy prompt").tag(BridgeTarget?.none)
                        ForEach(targets) { item in Text(item.name).tag(Optional(item)) }
                    }
                    .disabled(sending)
                }
                if let location = session.client?.inboxLocation {
                    let destination = session.target.map { "\($0.name) + inbox · \(location)" } ?? "AI inbox · \(location)"
                    Label(destination, systemImage: "tray").lineLimit(1).truncationMode(.middle).help(destination)
                }
                TextField("Add instructions (optional)", text: $note, axis: .vertical)
                    .lineLimit(3...6).textFieldStyle(.plain).focused($focused)
                    .padding(12).studioCard(radius: 10, fill: FoveoTheme.card)
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(focused ? FoveoTheme.cyan : .clear))
                    .onAppear { focused = true }
                    .disabled(sending)
                Text(session.target == nil ? "Paste the copied prompt into your AI chat." : "A prompt will also be copied.")
                    .font(.callout).foregroundStyle(.secondary)
                if let error = session.errorMessage { Text(error).foregroundStyle(.secondary) }
                HStack {
                    if sending { ProgressView().controlSize(.small) }
                    Spacer()
                    cancelButton
                    Button("Send", action: send).buttonStyle(StudioButton(primary: true, small: true))
                        .keyboardShortcut(.return, modifiers: .command)
                }
                .disabled(sending)
            }
        }
        .padding(16).frame(width: 348).studioChrome()
        // Report the full ideal height to the popover even under its previous size proposal.
        .fixedSize(horizontal: false, vertical: true)
        .task {
            guard !Outside.isInert, case .checking = session.state, let bridge = session.client else { return }
            do {
                if bridge.isDefaultInbox { _ = try await LocalInbox.shared.ready() }
                let targets = try await bridge.connectedTargets()
                if !Task.isCancelled { session.state = .connected(targets) }
            } catch {
                if !Task.isCancelled { session.state = .needsSetup(error.localizedDescription) }
            }
        }
    }

    private var cancelButton: some View {
        Button("Cancel") { dismiss() }.buttonStyle(.plain).foregroundStyle(.secondary).keyboardShortcut(.cancelAction)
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
        guard session.canSend, let bridge = session.client else { return }
        session.sending = true
        session.errorMessage = nil
        let inputs = shots.map(DesktopBatch.Input.init)
        let note = note, target = session.target
        Task {
            defer { session.sending = false }
            do {
                let batch = try await Task.detached(priority: .userInitiated) {
                    try DesktopBatch(inputs, note: note, target: target)
                }.value
                let result = try await bridge.send(batch)
                Clipboard.write(string: result.prompt)
                shots.forEach { Usage.used($0.url, how: "send-to-ai") }
                LibraryIndex.shared.scheduleRescan()
                ActivityLog.record(.sendToAI, ["count": shots.count, "pins": batch.pins.count])
                if result.dispatched == true, let name = result.targetName ?? target?.name {
                    session.state = .sent("Sent to \(name). Prompt copied.")
                } else if target != nil {
                    session.state = .sent("Saved to your inbox. Direct send failed. Paste the copied prompt into chat.")
                } else {
                    session.state = .sent("Saved to your AI inbox. Paste the copied prompt into chat.")
                }
                try? await Task.sleep(for: .seconds(1.6))
                dismiss()
            } catch { session.sendFailed(error) }
        }
    }
}
