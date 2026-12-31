import AppKit
import SwiftUI

extension Notification.Name {
    static let foveoBatchSent = Notification.Name("FoveoBatchSent")
}

struct SendToAI: View {
    enum Placement {
        /// `quick` is the capture card's hover bar.
        case header, editor, library, tile, quick, card, inbox

        var isSplit: Bool {
            switch self {
            case .card, .header, .editor, .inbox: true
            case .library, .tile, .quick: false
            }
        }

        var isPrimary: Bool {
            switch self {
            case .card, .header, .editor, .library: true
            case .tile, .quick, .inbox: false
            }
        }
    }

    @Environment(\.quickBarLabels) private var quickBarLabels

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
        case .card: "Send"
        case .editor, .library, .tile: "Send to agent"
        case .quick: "Send to AI"
        case .inbox: confirmed ? "Sent" : "Send Again"
        }
    }

    /// The thread a 1-click Send goes to, remembered from the last pick for this Hub.
    private var rememberedTarget: BridgeTarget? { Self.oneClickTarget(for: placement) }

    /// Inbox resends keep their own routing; every other 1-click Send follows the last thread picked
    /// for the Hub this Mac uses.
    @MainActor static func oneClickTarget(for placement: Placement, hub: String = BridgeSettings.address,
                               defaults: UserDefaults = .standard) -> BridgeTarget? {
        guard placement != .inbox else { return nil }
        return TargetMemory.remembered(for: hub, defaults: defaults)
    }

    private var primaryHelp: String {
        let destination = rememberedTarget.map { " to \($0.name)" } ?? " to your agent"
        switch placement {
        case .card: return "Send\(destination) and dismiss. Hold ⌥ to keep it on the stack"
        case .header: return "Send all\(destination) and dismiss. Hold ⌥ to keep them on the stack"
        case .editor: return "Send\(destination) and close (⌘↩)"
        case .inbox: return "Send again as a new batch"
        case .library, .tile, .quick: return title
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
            } else if placement == .quick {
                Button(action: triggerOptionsPopover) {
                    HStack(spacing: 4) {
                        Image(systemName: "paperplane")
                        if quickBarLabels { Text(title) }
                    }
                }
                .buttonStyle(QuickBarButton())
                .help(title).accessibilityLabel(title)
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
        let target = rememberedTarget
        Task {
            defer { setBusy(false) }
            switch await Self.sendDirect(selected, to: target, keep: keep, onSent: onSent) {
            case .gone(let session), .notSaved(let session):
                // The popover says what went wrong and, for a place that is gone, asks for another.
                setPrepared(session)
                showing = true
            case .saved(let receipt):
                if placement == .editor || placement == .card || placement == .header {
                    SendHUD.show(batchId: receipt.batchId,
                                 target: receipt.targetName ?? target?.name,
                                 arrived: receipt.arrived(at: target))
                }
            }
        }
    }

    /// What one press of Send led to.
    enum Direct {
        case gone(SendPopover.Session)
        case saved(BridgeReceipt)
        case notSaved(SendPopover.Session)
    }

    /// `onSent` is what makes a card or window say Sent and go away, so a refused batch never reaches it.
    @MainActor static func sendDirect(
        _ shots: [Shot],
        to target: BridgeTarget?,
        keep: Bool,
        connect: (() throws -> BridgeClient)? = nil,
        store: LocalInboxStore? = nil,
        board: NSPasteboard? = nil,
        onSent: (([Shot], Bool) -> Void)?
    ) async -> Direct {
        // One session, so the Hub that was asked is the one that is sent to.
        let session = SendPopover.Session(shots: shots, connect: connect ?? BridgeSettings.client)
        if let target, await session.isGone(target) { return .gone(session) }
        let result = await deliver(shots: shots, target: target, connect: connect, in: session, store: store, board: board)
        guard case .sent(let receipt) = result.outcome else { return .notSaved(result.session) }
        if receipt.arrived(at: target) { onSent?(shots, keep) }
        return .saved(receipt)
    }

    @MainActor
    static func deliver(
        shots: [Shot],
        note: String = "",
        target: BridgeTarget? = nil,
        connect: (() throws -> BridgeClient)? = nil,
        in opened: SendPopover.Session? = nil,
        readyLocal: (@MainActor () async throws -> BridgeClient)? = nil,
        hasConfiguredLocalAgent: ((String) -> Bool)? = nil,
        store: LocalInboxStore? = nil,
        board: NSPasteboard? = nil
    ) async -> (session: SendPopover.Session, outcome: SendPopover.Session.Outcome) {
        let session = opened ?? SendPopover.Session(shots: shots, connect: connect ?? BridgeSettings.client)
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
        let shape = RoundedRectangle(cornerRadius: 7)
        let active = enabled && !busy
        let highlight = primary ? Color.white : FoveoTheme.ink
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

            (primary ? Color.white.opacity(0.28) : FoveoTheme.border)
                .frame(width: 1, height: 15)

            Button(action: onOptions) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .frame(width: 24, height: 28)
                    .background(highlight.opacity(hoverOptions && active ? 0.08 : 0))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Choose a destination or add a note")
            .accessibilityLabel("\(title) options")
            .onHover { hoverOptions = $0 }
        }
        .fixedSize(horizontal: true, vertical: true)
        .foregroundStyle(primary ? FoveoTheme.onAccent : FoveoTheme.ink)
        .background(primary ? FoveoTheme.accent : MacChrome.raised, in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(primary ? Color.black.opacity(0.18) : MacChrome.line2).allowsHitTesting(false))
        .compositingGroup()
        .shadow(color: primary ? FoveoTheme.accent.opacity(0.3) : .black.opacity(0.07), radius: primary ? 4 : 1, y: 1)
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
    @State private var query = ""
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
            /// Kept in the Inbox; the place it was meant for didn't take it.
            case refused(String)
        }

        enum Outcome: Equatable {
            case sent(BridgeReceipt)
            case copiedFallback(queued: Bool)
            case failed(String)
        }

        @Published var state: State
        @Published var target: BridgeTarget?
        /// The place picked last time, when the Hub no longer lists it.
        @Published var goneTarget: String?
        @Published var sending = false
        @Published var errorMessage: String?

        var canSend: Bool {
            if case .connected = state { return !sending }
            return false
        }

        init(shots: [Shot], connect: () throws -> BridgeClient = BridgeSettings.client) {
            self.shots = shots
            pinCount = shots.reduce(0) { total, shot in
                let edits = DesktopBatch.Input.currentEdits(for: shot)
                let notes = (edits?.pins.map(\.text) ?? []) + (edits?.video?.pins.map(\.note) ?? [])
                return total + notes.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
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
            try Self.write(batch, title: id.map { "Foveo batch \($0)" } ?? "Foveo screenshots", to: board)
            let receipt = id.map { Usage.receiptKey($0, destination: BridgeSettings.defaultURL) }
            shots.forEach { Usage.used($0.url, how: "send-to-ai", receipt: receipt) }
            state = .copied(queued: id != nil)
        }

        /// The batch's PNGs on the clipboard, oldest first, with the prompt as text on the first one.
        static func write(_ batch: DesktopBatch, title: String, to board: NSPasteboard) throws {
            var lines = ["\(title) · \(batch.appName)"]
            if !batch.batchNote.isEmpty { lines.append(batch.batchNote) }
            for pin in batch.pins {
                let place = pin.x.flatMap { x in pin.y.map { " (\(Int(x)), \(Int($0)))" } } ?? ""
                lines.append("Screenshot \(pin.captureIndex + 1) · Pin #\(pin.number)\(place) · \(pin.note)")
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
                    // A picked place answers for itself, whoever else is connected.
                    if checkLocalClients && target == nil && bridge.isLocalInbox {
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
                            let why = result.dispatchReason ?? "The thread didn’t answer."
                            state = .refused("Saved to your Inbox, not sent. \(why) The prompt is copied.")
                        } else {
                            state = .sent("Saved to your Inbox. Paste the copied prompt into your agent.")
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

        /// Whether the Hub answered and no longer lists this place. It then offers what the Hub does list, so the
        /// popover needn't ask again. A Hub that can't say leaves it to the send.
        func isGone(_ place: BridgeTarget) async -> Bool {
            guard let list = try? await client?.targetList(), list.error == nil,
                  !list.targets.contains(where: { $0.id == place.id }) else { return false }
            goneTarget = place.name
            state = .connected(list.targets)
            return true
        }

        /// Asks the Hub what it lists and offers it. False when nobody here would read the Inbox.
        func look(remembered: BridgeTarget?, hasConfiguredLocalAgent: ((String) -> Bool)? = nil) async throws -> Bool {
            guard let bridge = client else { return false }
            if bridge.isDefaultInbox { _ = try await LocalInbox.shared.ready() }
            let clients = try await bridge.connectedClients()
            try Task.checkCancellation()
            let list = try await bridge.targetList()
            let targets = list.targets
            let found = targets.first { $0.id == remembered?.id }
            let gone = found == nil && list.error == nil ? remembered?.name : nil
            if bridge.isLocalInbox && clients.isEmpty && targets.isEmpty && gone == nil {
                let token = bridge.token
                let configured: Bool
                if let hasConfiguredLocalAgent {
                    configured = hasConfiguredLocalAgent(token)
                } else {
                    configured = await Task.detached(priority: .utility) {
                        !AgentConnector().configuredAgents(token: token).isEmpty
                    }.value
                }
                if !configured { return false }
            }
            try Task.checkCancellation()
            target = found
            goneTarget = gone
            state = .connected(targets)
            return true
        }

        /// After the Hub took the batch: how long the popover stays, and who hears it went.
        func close(after receipt: BridgeReceipt, target: BridgeTarget?, keep: Bool,
                   dismiss: () -> Void, onSent: (([Shot], Bool) -> Void)?,
                   wait: (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) async {
            if !receipt.arrived(at: target) {
                await wait(5)
                dismiss()
            } else if let onSent {
                dismiss()
                onSent(shots, keep)
            } else {
                await wait(1.6)
                dismiss()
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

    /// Targets matching the search, by name, in the Hub's order.
    static func filter(_ targets: [BridgeTarget], query: String) -> [BridgeTarget] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !search.isEmpty else { return targets }
        return targets.filter { $0.name.localizedStandardContains(search) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Send to agent").font(.system(size: 14, weight: .semibold))
                Spacer()
                let shotLabel = "\(shots.count) capture\(shots.count == 1 ? "" : "s")"
                let pinLabel = session.pinCount > 0 ? " · \(session.pinCount) pin\(session.pinCount == 1 ? "" : "s")" : ""
                Text(shotLabel + pinLabel).font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            switch session.state {
            case .sent(let message):
                HStack(spacing: 8) {
                    StatusDot(status: .resolved, size: 14)
                    Text(message).fixedSize(horizontal: false, vertical: true)
                }
            case .refused(let message):
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(FoveoTheme.accent)
                    Text(message).fixedSize(horizontal: false, vertical: true)
                }
            case .checking:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Checking your Hub…").foregroundStyle(.secondary)
                    Spacer()
                    cancelButton
                }
            case .fallback:
                if let error = session.errorMessage {
                    Text(error).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Try Again") { Task { await fallback() } }.buttonStyle(StudioButton(small: true))
                        connectButton
                        Spacer()
                        cancelButton
                    }
                } else {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Copying image and prompt…").foregroundStyle(.secondary)
                    }
                }
            case .copied(let queued):
                Label(queued ? "Copied image and prompt. Paste into your agent’s chat."
                             : "Copied image and prompt. Paste into your agent’s chat (not saved to the Inbox).",
                      systemImage: "doc.on.clipboard")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    connectButton
                    Spacer()
                    Button("Done", action: dismiss).buttonStyle(StudioButton(small: true))
                }
            case .connected(let targets):
                if let gone = session.goneTarget {
                    Text("“\(gone)” isn’t in the list any more. This goes to your Inbox unless you pick another.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                destination(targets)
                TextField("Add a note (optional)", text: $note, axis: .vertical)
                    .lineLimit(2...5).textFieldStyle(.plain).focused($focused)
                    .padding(10).studioCard(radius: 8, fill: FoveoTheme.canvas)
                    .overlay(RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(focused ? FoveoTheme.accent.opacity(0.65) : FoveoTheme.border, lineWidth: 1))
                    .onAppear { focused = true }
                    .disabled(sending)
                Label("Redactions are burned in before it leaves your Mac.", systemImage: "lock.fill")
                    .font(.caption).foregroundStyle(.secondary).frame(height: 16)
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
            guard case .checking = session.state, session.client != nil else { return }
            do {
                let ready = try await session.look(remembered: TargetMemory.remembered(for: BridgeSettings.address))
                if !ready && !Task.isCancelled { await fallback() }
            } catch {
                if !Task.isCancelled { await fallback() }
            }
        }
    }

    /// Where the batch goes: the Inbox alone, or straight into one of the Hub's live threads.
    /// Long lists get type-to-filter search.
    @ViewBuilder
    private func destination(_ targets: [BridgeTarget]) -> some View {
        let location: String = session.client?.inboxLocation ?? "this Mac"
        let place = location == "this Mac" ? "This Mac" : location
        if targets.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "tray").foregroundStyle(FoveoTheme.secondary)
                Text("Inbox · \(place)").lineLimit(1).truncationMode(.middle)
            }
            .font(.callout).padding(.horizontal, 10).frame(height: 28)
            .background(FoveoTheme.panel, in: Capsule())
        } else {
            VStack(alignment: .leading, spacing: 6) {
                if targets.count > 5 {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").font(.system(size: 11.5)).foregroundStyle(.secondary)
                        TextField("Search \(targets.count) threads", text: $query).textFieldStyle(.plain)
                            .accessibilityLabel("Search threads")
                    }
                    .font(.callout).padding(.horizontal, 9).frame(height: 28)
                    .studioCard(radius: 7, fill: FoveoTheme.canvas)
                }
                ScrollView {
                    VStack(spacing: 2) {
                        if query.isEmpty {
                            targetRow(name: "Inbox only", detail: place, symbol: "tray", selected: session.target == nil) {
                                session.target = nil
                            }
                        }
                        let matches = Self.filter(targets, query: query)
                        ForEach(matches) { item in
                            targetRow(name: item.name, detail: nil, symbol: "bubble.left.and.text.bubble.right",
                                      selected: session.target == item) {
                                session.target = item
                            }
                        }
                        if matches.isEmpty {
                            Text("No threads match").font(.callout).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                        }
                    }
                }
                .frame(maxHeight: 176)
                .fixedSize(horizontal: false, vertical: targets.count < 5)
            }
            .disabled(sending)
        }
    }

    private func targetRow(name: String, detail: String?, symbol: String, selected: Bool,
                           pick: @escaping () -> Void) -> some View {
        Button(action: pick) {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 12))
                    .foregroundStyle(selected ? FoveoTheme.accent : FoveoTheme.secondary).frame(width: 16)
                Text(name).lineLimit(1).truncationMode(.tail)
                if let detail { Text(detail).foregroundStyle(.tertiary).lineLimit(1) }
                Spacer(minLength: 4)
                if selected { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(FoveoTheme.accent) }
            }
            .font(.callout).padding(.horizontal, 8).frame(height: 28)
            .background(selected ? FoveoTheme.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var connectButton: some View {
        Button("Connect an agent") {
            dismiss()
            FoveoStudioWindow.showSettings(.connections)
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
        TargetMemory.remember(target, for: BridgeSettings.address)
        Task {
            guard case .sent(let receipt) = await session.deliver(note: note, target: target) else { return }
            await session.close(after: receipt, target: target, keep: keep, dismiss: dismiss, onSent: onSent)
        }
    }
}

/// The thread a 1-click Send (⌘↩) goes to: whatever you last picked in the Send popover for this
/// Hub. Picking "Inbox only" forgets it.
@MainActor
enum TargetMemory {
    static let key = "send.lastTargets"

    static func hubKey(_ address: String) -> String {
        var trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }

    static func remembered(for hub: String, defaults: UserDefaults = .standard) -> BridgeTarget? {
        guard let all = defaults.dictionary(forKey: key) as? [String: [String: String]],
              let entry = all[hubKey(hub)], let id = entry["id"], !id.isEmpty else { return nil }
        return BridgeTarget(id: id, name: entry["name"] ?? id)
    }

    static func remember(_ target: BridgeTarget?, for hub: String, defaults: UserDefaults = .standard) {
        var all = defaults.dictionary(forKey: key) as? [String: [String: String]] ?? [:]
        all[hubKey(hub)] = target.map { ["id": $0.id, "name": $0.name] }
        defaults.set(all, forKey: key)
    }
}

/// Lightweight non-blocking floating confirmation after 1-click Send.
@MainActor
enum SendHUD {
    private static var panel: NSPanel?
    private static var dismissTask: Task<Void, Never>?

    static func message(for batchId: String, target: String? = nil, arrived: Bool = true) -> String {
        let trimmed = batchId.trimmingCharacters(in: .whitespacesAndNewlines)
        let verb = arrived ? "Sent" : "Saved"
        var prefix = trimmed.isEmpty ? verb : "\(verb) \(trimmed)"
        if let target, !target.isEmpty { prefix += arrived ? " to \(target)" : ", not sent to \(target)" }
        return "\(prefix) · Prompt copied (⌘V)"
    }

    static func show(batchId: String, target: String? = nil, arrived: Bool = true) {
        guard Outside.allows("send-hud") else { return }
        dismissTask?.cancel()
        panel?.orderOut(nil)
        panel = nil

        let text = message(for: batchId, target: target, arrived: arrived)
        let content = HStack(spacing: 8) {
            if arrived {
                StatusDot(status: .resolved, size: 15)
            } else {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(FoveoTheme.accent)
            }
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
            try? await Task.sleep(for: .seconds(arrived ? 2 : 5))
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
