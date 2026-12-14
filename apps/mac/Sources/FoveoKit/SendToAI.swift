import AppKit
import SwiftUI

extension Notification.Name {
    static let foveoBatchSent = Notification.Name("FoveoBatchSent")
}

struct SendToAI: View {
    enum Placement {
        case header, editor, library, tile, card, inbox

        var isSplit: Bool {
            switch self {
            case .card, .header, .editor, .inbox: true
            case .library, .tile: false
            }
        }

        var isPrimary: Bool {
            switch self {
            case .card, .header, .editor, .library: true
            case .tile, .inbox: false
            }
        }
    }

    let shots: () -> [Shot]
    let placement: Placement
    @Binding var showing: Bool
    var confirmed = false
    private var externalPrepared: Binding<SendPopover.Session?>?
    private var externalBusy: Binding<Bool>?
    var beforeSend: () -> Bool
    var onSent: (([Shot], Bool) -> Void)?

    @State private var localPrepared: SendPopover.Session?
    @State private var localBusy = false

    init(shots: @autoclosure @escaping () -> [Shot],
         placement: Placement,
         showing: Binding<Bool>,
         confirmed: Bool = false,
         prepared: Binding<SendPopover.Session?>? = nil,
         busy: Binding<Bool>? = nil,
         beforeSend: @escaping () -> Bool = { true },
         onSent: (([Shot], Bool) -> Void)? = nil) {
        self.shots = shots
        self.placement = placement
        _showing = showing
        self.confirmed = confirmed
        self.externalPrepared = prepared
        self.externalBusy = busy
        self.beforeSend = beforeSend
        self.onSent = onSent
    }

    private var activePrepared: SendPopover.Session? {
        externalPrepared?.wrappedValue ?? localPrepared
    }

    private func setPrepared(_ session: SendPopover.Session?) {
        if let externalPrepared { externalPrepared.wrappedValue = session }
        else { localPrepared = session }
    }

    private var isBusy: Bool {
        externalBusy?.wrappedValue ?? localBusy
    }

    private func setBusy(_ value: Bool) {
        if let externalBusy { externalBusy.wrappedValue = value }
        else { localBusy = value }
    }

    private var title: String {
        switch placement {
        case .header: "Send All"
        case .editor, .card: "Send"
        case .inbox: confirmed ? "Sent" : "Send Again"
        case .library, .tile: "Send to AI"
        }
    }

    private var primaryHelp: String {
        switch placement {
        case .card: "Send to AI and dismiss. Hold ⌥ to keep it on the stack"
        case .header: "Send all to AI and dismiss. Hold ⌥ to keep them on the stack"
        case .editor: "Send to AI and close (⌘↩)"
        case .inbox: "Send again to AI"
        case .library, .tile: title
        }
    }

    var body: some View {
        Group {
            if placement.isSplit {
                SplitSendButton(
                    title: title,
                    symbol: placement == .header ? nil : (confirmed ? "checkmark" : "paperplane"),
                    keycap: placement == .editor ? "⌘↩" : nil,
                    primary: placement.isPrimary,
                    busy: isBusy,
                    shortcutEnabled: placement == .editor && !showing,
                    primaryHelp: primaryHelp,
                    onPrimary: triggerDirectSend,
                    onOptions: triggerOptionsPopover
                )
            } else {
                Button(action: triggerOptionsPopover) {
                    HStack(spacing: 5) {
                        Image(systemName: "paperplane")
                        Text(title)
                    }
                }
                .buttonStyle(StudioButton(primary: placement.isPrimary, small: true))
                .help(title)
            }
        }
        .background(SendAnchor(
            shots: shots,
            placement: placement,
            showing: $showing,
            prepared: activePrepared,
            clearPrepared: { setPrepared(nil) },
            onSent: onSent
        ))
    }

    private func triggerOptionsPopover() {
        guard Outside.allows("send-to-ai"), !isBusy, beforeSend() else { return }
        setPrepared(nil)
        showing = true
    }

    private func triggerDirectSend() {
        guard Outside.allows("send-to-ai"), !isBusy else { return }
        let keep = NSEvent.modifierFlags.contains(.option)
        guard beforeSend() else { return }
        let selected = shots()
        guard !selected.isEmpty else { return }
        setBusy(true)
        Task {
            defer { setBusy(false) }
            let result = await Self.deliver(shots: selected)
            switch result.outcome {
            case .sent(let receipt):
                onSent?(selected, keep)
                if placement == .editor || placement == .card || placement == .header {
                    SendHUD.show(batchId: receipt.batchId)
                }
            case .copiedFallback, .failed:
                setPrepared(result.session)
                showing = true
            }
        }
    }

    @MainActor
    static func deliver(
        shots: [Shot],
        note: String = "",
        target: BridgeTarget? = nil,
        connect: (() throws -> BridgeClient)? = nil,
        readyLocal: (@MainActor () async throws -> BridgeClient)? = nil,
        hasConfiguredLocalAgent: ((String) -> Bool)? = nil,
        store: LocalInboxStore? = nil,
        board: NSPasteboard? = nil
    ) async -> (session: SendPopover.Session, outcome: SendPopover.Session.Outcome) {
        let session = SendPopover.Session(shots: shots, connect: connect ?? BridgeSettings.client)
        let outcome = await session.deliver(
            note: note,
            target: target,
            checkLocalClients: true,
            useDefaultLocalFallback: connect == nil,
            readyLocal: readyLocal ?? { try await LocalInbox.shared.ready() },
            hasConfiguredLocalAgent: hasConfiguredLocalAgent,
            store: store ?? LocalInboxStore(directory: LocalInboxStore.directory),
            board: board ?? Clipboard.board
        )
        return (session, outcome)
    }
}

private struct SplitSendButton: View {
    let title: String
    let symbol: String?
    let keycap: String?
    let primary: Bool
    let busy: Bool
    let shortcutEnabled: Bool
    let primaryHelp: String
    let onPrimary: () -> Void
    let onOptions: () -> Void

    @Environment(\.isEnabled) private var enabled
    @State private var hoverPrimary = false
    @State private var hoverOptions = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        let active = enabled && !busy
        let highlight = primary ? FoveoTheme.onInk : FoveoTheme.ink
        HStack(spacing: 0) {
            Button(action: onPrimary) {
                HStack(spacing: 5) {
                    if let symbol {
                        Image(systemName: symbol)
                    }
                    Text(title)
                    if let keycap {
                        Keycap(keycap, inverted: primary)
                    }
                }
                .font(.system(size: 12, weight: primary ? .semibold : .medium))
                .lineLimit(1)
                .padding(.leading, 10)
                .padding(.trailing, 8)
                .frame(height: 28)
                .background(highlight.opacity(hoverPrimary && active ? 0.08 : 0))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(shortcutEnabled ? KeyboardShortcut(.return, modifiers: .command) : nil)
            .help(primaryHelp)
            .onHover { hoverPrimary = $0 }

            (primary ? FoveoTheme.onInk.opacity(0.18) : FoveoTheme.border)
                .frame(width: 1, height: 15)

            Button(action: onOptions) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .frame(width: 24, height: 28)
                    .background(highlight.opacity(hoverOptions && active ? 0.08 : 0))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Choose destination or add a note")
            .accessibilityLabel("\(title) options")
            .onHover { hoverOptions = $0 }
        }
        .fixedSize(horizontal: true, vertical: true)
        .foregroundStyle(primary ? FoveoTheme.onInk : FoveoTheme.ink)
        .background(primary ? FoveoTheme.ink : FoveoTheme.card, in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(primary ? .clear : FoveoTheme.line).allowsHitTesting(false))
        .compositingGroup()
        .shadow(color: .black.opacity(0.05), radius: 1, y: 1)
        .opacity(!enabled ? 0.45 : (busy ? 0.72 : 1))
        .disabled(busy)
    }
}

private final class PassiveAnchorView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// Keep the native popover anchored to the button while its content grows or shrinks.
private struct SendAnchor: NSViewRepresentable {
    let shots: () -> [Shot]
    let placement: SendToAI.Placement
    @Binding var showing: Bool
    let prepared: SendPopover.Session?
    let clearPrepared: () -> Void
    let onSent: (([Shot], Bool) -> Void)?

    func makeCoordinator() -> SendPresentation { SendPresentation() }
    func makeNSView(context: Context) -> NSView { PassiveAnchorView() }

    func updateNSView(_ anchor: NSView, context: Context) {
        let presentation = context.coordinator
        presentation.onSent = onSent
        guard showing else {
            if presentation.popover.isShown { presentation.popover.close() }
            return
        }
        guard !presentation.popover.isShown, anchor.window != nil, Outside.allows("send-to-ai") else { return }
        let session = prepared ?? .init(shots: shots())
        presentation.prepare(session) {
            clearPrepared()
            showing = false
        }
        let edge: NSRectEdge = (placement == .editor || placement == .inbox) ? .minY : .maxY
        presentation.popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: edge)
    }

    static func dismantleNSView(_ view: NSView, coordinator: SendPresentation) {
        coordinator.popover.close()
    }
}

@MainActor
final class SendPresentation: NSObject, NSPopoverDelegate {
    let popover = NSPopover()
    var onSent: (([Shot], Bool) -> Void)?
    private var onClose: (() -> Void)?
    private var session: SendPopover.Session?

    func prepare(_ session: SendPopover.Session, onClose: @escaping () -> Void) {
        self.session = session
        self.onClose = onClose
        popover.delegate = self
        popover.behavior = .transient
        let content = SendPopover(
            session: session,
            dismiss: { [weak self] in
                guard let self, self.session === session else { return }
                self.popover.close()
            },
            onSent: onSent.map { callback in
                { shots, keep in callback(shots, keep) }
            }
        )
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
    private let onSent: (([Shot], Bool) -> Void)?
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
            case fallback
            case copied(queued: Bool)
            case connected([BridgeTarget])
            case sent(String)
        }

        enum Outcome: Equatable {
            case sent(BridgeReceipt)
            case copiedFallback(queued: Bool)
            case failed(String)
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
                state = .fallback
            }
        }

        // Use the exact rendered bytes for the inbox and clipboard, including redactions.
        func copyAndQueue(in store: LocalInboxStore, board: NSPasteboard, note: String = "",
                          rendered: DesktopBatch? = nil) async throws {
            guard !sending else { return }
            sending = true
            defer { sending = false }
            let inputs = shots.map(DesktopBatch.Input.init)
            let (batch, id) = try await Task.detached(priority: .userInitiated) {
                let batch = try rendered ?? DesktopBatch(inputs, note: note)
                do {
                    _ = try store.prepare()
                    let id = try store.submit(InboxSubmission(local: batch)).string("batchId")
                    return (batch, Optional(id))
                } catch {
                    // A read-only or full inbox must not prevent copying the redacted images.
                    return (batch, nil)
                }
            }.value
            let title = id.map { "Foveo batch \($0)" } ?? "Foveo screenshots"
            var lines = ["\(title) · \(batch.appName)"]
            if !note.isEmpty { lines.append(note) }
            for pin in batch.pins {
                lines.append("Screenshot \(pin.captureIndex + 1) · Pin #\(pin.number) (\(Int(pin.x)), \(Int(pin.y))) · \(pin.note)")
            }
            lines.append("Use the attached screenshots as context for the notes.")
            let items = try batch.captures.enumerated().map { index, capture in
                let item = NSPasteboardItem()
                guard item.setData(capture.png, forType: .png) else { throw BridgeError.image }
                if index == 0, !item.setString(lines.joined(separator: "\n"), forType: .string) { throw BridgeError.image }
                return item
            }
            board.clearContents()
            guard board.writeObjects(items) else { throw BridgeError.image }
            let receipt = id.map { Usage.receiptKey($0, destination: BridgeSettings.defaultURL) }
            shots.forEach { Usage.used($0.url, how: "send-to-ai", receipt: receipt) }
            state = .copied(queued: id != nil)
        }

        func deliver(
            note: String = "",
            target: BridgeTarget? = nil,
            checkLocalClients: Bool = false,
            useDefaultLocalFallback: Bool = false,
            readyLocal: (@MainActor () async throws -> BridgeClient)? = nil,
            hasConfiguredLocalAgent: ((String) -> Bool)? = nil,
            store: LocalInboxStore? = nil,
            board: NSPasteboard? = nil
        ) async -> Outcome {
            guard !sending else { return .failed("Already sending") }
            let pasteboard = board ?? Clipboard.board
            let inboxStore = store ?? LocalInboxStore(directory: LocalInboxStore.directory)
            let startLocal = readyLocal ?? { try await LocalInbox.shared.ready() }
            sending = true
            errorMessage = nil
            let inputs = shots.map(DesktopBatch.Input.init)
            let batch: DesktopBatch
            do {
                batch = try await Task.detached(priority: .userInitiated) {
                    try DesktopBatch(inputs, note: note, target: target)
                }.value
            } catch {
                sending = false
                sendFailed(error)
                return .failed(errorMessage ?? error.localizedDescription)
            }

            var resolvedClient = client
            if resolvedClient == nil, useDefaultLocalFallback, BridgeSettings.address == BridgeSettings.defaultURL {
                resolvedClient = try? await startLocal()
            } else if let existing = resolvedClient, existing.isDefaultInbox {
                _ = try? await startLocal()
            }

            if let bridge = resolvedClient {
                do {
                    var shouldFallback = false
                    if checkLocalClients && bridge.isLocalInbox {
                        let clients = try await bridge.connectedClients()
                        let targets = try await bridge.targets()
                        let configured: Bool
                        if let hasConfiguredLocalAgent {
                            configured = hasConfiguredLocalAgent(bridge.token)
                        } else {
                            let token = bridge.token
                            configured = await Task.detached(priority: .utility) {
                                !AgentConnector().configuredAgents(token: token).isEmpty
                            }.value
                        }
                        shouldFallback = clients.isEmpty && targets.isEmpty && !configured
                    }
                    if !shouldFallback {
                        let result = try await bridge.send(batch)
                        sending = false
                        Clipboard.write(string: result.prompt, to: pasteboard)
                        let key = Usage.receiptKey(result.batchId, destination: bridge.base.absoluteString)
                        shots.forEach { Usage.used($0.url, how: "send-to-ai", receipt: key) }
                        if !Outside.isInert { LibraryIndex.shared.scheduleRescan() }
                        ActivityLog.record(.sendToAI, ["count": shots.count, "pins": batch.pins.count])
                        if result.dispatched == true, let name = result.targetName ?? target?.name {
                            state = .sent("Sent to \(name). Prompt copied.")
                        } else if target != nil {
                            state = .sent("Saved to your inbox. Direct send failed. Paste the copied prompt into chat.")
                        } else {
                            state = .sent("Saved to your AI inbox. Paste the copied prompt into chat.")
                        }
                        NotificationCenter.default.post(name: .foveoBatchSent, object: nil)
                        return .sent(result)
                    }
                    state = .fallback
                } catch {
                    sendFailed(error)
                    if case .fallback = state {
                        // Fall through to local copy + queue below using the already-rendered batch.
                    } else {
                        sending = false
                        return .failed(errorMessage ?? error.localizedDescription)
                    }
                }
            } else {
                state = .fallback
            }

            sending = false
            do {
                try await copyAndQueue(in: inboxStore, board: pasteboard, note: note, rendered: batch)
                if !Outside.isInert { LibraryIndex.shared.scheduleRescan() }
                NotificationCenter.default.post(name: .foveoBatchSent, object: nil)
                if case .copied(let queued) = state {
                    return .copiedFallback(queued: queued)
                }
                return .copiedFallback(queued: false)
            } catch {
                errorMessage = error.localizedDescription
                return .failed(error.localizedDescription)
            }
        }

        func sendFailed(_ error: Error) {
            switch error as? BridgeError {
            case .unauthorized, .unreachable, .notPaired, .rejected:
                state = .fallback
            default:
                errorMessage = error.localizedDescription
            }
        }
    }

    init(session: Session, dismiss: @escaping () -> Void = {}, onSent: (([Shot], Bool) -> Void)? = nil) {
        self.session = session
        self.dismiss = dismiss
        self.onSent = onSent
    }

    private var shots: [Shot] { session.shots }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                FoveoMark(size: 20)
                Text("Send to AI").font(.system(size: 15, weight: .semibold))
                Spacer()
                let shotLabel = "\(shots.count) screenshot\(shots.count == 1 ? "" : "s")"
                let pinLabel = session.pinCount > 0 ? " · \(session.pinCount) pin\(session.pinCount == 1 ? "" : "s")" : ""
                Text(shotLabel + pinLabel).font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            switch session.state {
            case .sent(let message):
                HStack(spacing: 8) { Circle().fill(FoveoTheme.ready).frame(width: 6, height: 6); Text(message) }
            case .checking:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Checking connection…").foregroundStyle(.secondary)
                    Spacer()
                    cancelButton
                }
            case .fallback:
                if let error = session.errorMessage {
                    Text(error).foregroundStyle(.secondary)
                    HStack {
                        Button("Try Again") { Task { await fallback() } }.buttonStyle(StudioButton(small: true))
                        connectButton
                        Spacer()
                        cancelButton
                    }
                } else {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Copying screenshot and prompt…").foregroundStyle(.secondary)
                    }
                }
            case .copied(let queued):
                Label("Copied to clipboard. Connect an agent to send directly.", systemImage: "checkmark.circle.fill")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !queued {
                    Text("Couldn’t save to the local inbox. Paste the copy into your chat.").font(.callout).foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    connectButton
                    Spacer()
                    Button("Done", action: dismiss).buttonStyle(StudioButton(small: true))
                }
            case .connected(let targets):
                if !targets.isEmpty {
                    Picker("Send to", selection: $session.target) {
                        Text("AI inbox + copy prompt").tag(BridgeTarget?.none)
                        ForEach(targets) { item in Text(item.name).tag(Optional(item)) }
                    }
                    .disabled(sending)
                }
                if let location = session.client?.inboxLocation {
                    let place = location == "this Mac" ? "This Mac" : location
                    let destination = session.target.map { "\($0.name) + inbox · \(place)" } ?? "AI inbox · \(place)"
                    Label(destination, systemImage: "tray").font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(destination)
                }
                TextField("Add instructions (optional)", text: $note, axis: .vertical)
                    .lineLimit(3...6).textFieldStyle(.plain).focused($focused)
                    .padding(11).studioCard(radius: 8, fill: FoveoTheme.canvas)
                    .overlay(RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(focused ? FoveoTheme.accent.opacity(0.65) : FoveoTheme.border, lineWidth: 1))
                    .onAppear { focused = true }
                    .disabled(sending)
                Text(session.target == nil ? "Prompt copies automatically to paste into chat." : "Prompt also copied to clipboard.")
                    .font(.caption).foregroundStyle(.secondary)
                if let error = session.errorMessage { Text(error).font(.callout).foregroundStyle(.secondary) }
                HStack(spacing: 10) {
                    if sending { ProgressView().controlSize(.small) }
                    Spacer()
                    cancelButton
                    Button(action: send) {
                        HStack(spacing: 6) { Text("Send"); Keycap("⌘↩", inverted: true) }
                    }.buttonStyle(StudioButton(primary: true, small: true))
                        .keyboardShortcut(.return, modifiers: .command)
                }
                .disabled(sending)
            }
        }
        .padding(16).frame(width: 348).studioChrome(FoveoTheme.card)
        // Report the full ideal height to the popover even under its previous size proposal.
        .fixedSize(horizontal: false, vertical: true)
        .task {
            guard Outside.allows("send-to-ai") else { return }
            if case .copied = session.state {
                return
            }
            if case .fallback = session.state {
                if session.errorMessage == nil { await fallback() }
                return
            }
            guard case .checking = session.state, let bridge = session.client else { return }
            do {
                if bridge.isDefaultInbox { _ = try await LocalInbox.shared.ready() }
                let clients = try await bridge.connectedClients()
                try Task.checkCancellation()
                let targets = try await bridge.targets()
                let configured: Bool
                if bridge.isLocalInbox && clients.isEmpty && targets.isEmpty {
                    let token = bridge.token
                    configured = await Task.detached(priority: .utility) {
                        !AgentConnector().configuredAgents(token: token).isEmpty
                    }.value
                } else {
                    configured = false
                }
                if bridge.isLocalInbox && clients.isEmpty && targets.isEmpty && !configured && !Task.isCancelled { return await fallback() }
                if !Task.isCancelled { session.state = .connected(targets) }
            } catch {
                if !Task.isCancelled { await fallback() }
            }
        }
    }

    private var connectButton: some View {
        Button("Connect AI…") {
            dismiss()
            SettingsWindowController.showBridge()
        }.buttonStyle(StudioButton(primary: true, small: true))
    }

    private var cancelButton: some View {
        Button("Cancel") { dismiss() }.buttonStyle(.plain).foregroundStyle(.secondary).keyboardShortcut(.cancelAction)
    }

    private func fallback(_ rendered: DesktopBatch? = nil) async {
        session.errorMessage = nil
        session.state = .fallback
        do {
            try await session.copyAndQueue(in: LocalInboxStore(directory: LocalInboxStore.directory),
                                           board: Clipboard.board, note: note, rendered: rendered)
            if !Outside.isInert { LibraryIndex.shared.scheduleRescan() }
            NotificationCenter.default.post(name: .foveoBatchSent, object: nil)
        } catch {
            if !Task.isCancelled { session.errorMessage = error.localizedDescription }
        }
    }

    private func send() {
        guard session.canSend else { return }
        let keep = NSEvent.modifierFlags.contains(.option)
        let note = note, target = session.target
        Task {
            let outcome = await session.deliver(note: note, target: target)
            switch outcome {
            case .sent(let receipt):
                if let onSent {
                    if target != nil, receipt.dispatched != true {
                        try? await Task.sleep(for: .seconds(1.6))
                    }
                    dismiss()
                    onSent(shots, keep)
                } else {
                    try? await Task.sleep(for: .seconds(1.6))
                    dismiss()
                }
            case .copiedFallback:
                break
            case .failed:
                break
            }
        }
    }
}

/// Lightweight non-blocking floating confirmation after 1-click Send.
@MainActor
enum SendHUD {
    private static var panel: NSPanel?
    private static var dismissTask: Task<Void, Never>?

    static func message(for batchId: String) -> String {
        let trimmed = batchId.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = trimmed.isEmpty ? "Sent" : "Sent \(trimmed)"
        return "\(prefix) · Prompt copied (⌘V)"
    }

    static func show(batchId: String) {
        guard Outside.allows("send-hud") else { return }
        dismissTask?.cancel()
        panel?.orderOut(nil)
        panel = nil

        let text = message(for: batchId)
        let content = HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(FoveoTheme.ready)
                .font(.system(size: 14, weight: .semibold))
            Text(text)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(FoveoTheme.ink)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(FoveoTheme.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .padding(14)

        let host = NSHostingView(rootView: content)
        let size = host.fittingSize
        let screen = NSScreen.mainVisibleFrame
        let origin = CGPoint(
            x: screen.midX - size.width / 2,
            y: screen.minY + 48
        )
        let hud = NSPanel(
            contentRect: CGRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        hud.isOpaque = false
        hud.backgroundColor = .clear
        hud.hasShadow = false
        hud.ignoresMouseEvents = true
        hud.level = .floating
        hud.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hud.contentView = host
        hud.alphaValue = 0
        hud.orderFrontRegardless()
        panel = hud

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            hud.animator().alphaValue = 1
        }

        dismissTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, panel === hud else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                hud.animator().alphaValue = 0
            }, completionHandler: {
                MainActor.assumeIsolated {
                    if panel === hud {
                        hud.orderOut(nil)
                        panel = nil
                    }
                }
            })
        }
    }
}
