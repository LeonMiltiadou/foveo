import AppKit
import Network
import SwiftUI
import Testing
@testable import FoveoKit

private struct ConnectedTestHub {
    let folder: TempFolder
    let hub: LocalHub
    let url: URL
    let client: BridgeClient

    init() async throws {
        folder = try TempFolder()
        hub = LocalHub(directory: folder.url.appendingPathComponent(".foveo"))
        url = try await hub.start()
        client = try BridgeClient(url: url, manualToken: "", config: hub.store.config)
        var request = URLRequest(url: url.appendingPathComponent("mcp"), timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("Bearer " + client.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let handshake: JSONObject = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": ["clientInfo": ["name": "claude-code"]]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: handshake)
        let (_, response) = try await BridgeClient.session.data(for: request)
        try #require((response as? HTTPURLResponse)?.statusCode == 200)
    }
}

/// A Hub whose list of places and answer to a send are fixed, for the answers LocalHub never gives.
private final class AnsweringHub: @unchecked Sendable {
    let listener: NWListener
    private let queue = DispatchQueue(label: "answering-hub")
    private var received = 0
    var batches: Int { queue.sync { received } }

    init(targets: String, receipt: String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self, queue] connection in
            connection.start(queue: queue)
            let request = HubRequest()
            func answer() throws -> HubResponse {
                func reply(_ text: String) throws -> HubResponse {
                    try .json(try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? JSONObject))
                }
                switch (request.method, request.url.path) {
                case ("GET", "/health"): return try .json(["ok": true, "service": "foveo"])
                case ("GET", "/targets"): return try reply(targets)
                case ("POST", "/captures"):
                    self?.received += 1
                    return try reply(receipt)
                default: return .error(404)
                }
            }
            func receive() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, done, error in
                    guard let data, error == nil else { connection.cancel(); return }
                    do {
                        guard try request.append(data) else {
                            if done { connection.cancel() } else { receive() }
                            return
                        }
                        connection.send(content: try answer().bytes(origin: nil), completion: .contentProcessed { _ in
                            connection.cancel()
                        })
                    } catch {
                        Issue.record(error)
                        connection.cancel()
                    }
                }
            }
            receive()
        }
    }

    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready, .failed, .cancelled, .waiting:
                    listener.stateUpdateHandler = nil
                    if case .ready = state, let port = listener.port {
                        continuation.resume(returning: URL(string: "http://127.0.0.1:\(port.rawValue)")!)
                    } else { continuation.resume(throwing: BridgeError.unreachable) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }
}

@Suite(.serialized)
@MainActor
struct OneClickSendTests {
    private func makeCapture(_ folder: TempFolder, name: String, pinNote: String, created: Date = Date()) throws -> URL {
        let url = folder.url.appendingPathComponent(name + ".png")
        let ctx = try #require(CGContext(
            data: nil, width: 320, height: 180, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.94, green: 0.95, blue: 0.97, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        try ImageFile.writePNG(#require(ctx.makeImage()), to: url, pixelScale: 1)
        try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: url.path)
        Usage.noteSource(CaptureSource(app: "Foveo Studio", window: name), for: url)
        let edits = Markup(items: [
            Annotation(tool: .counter, points: [CGPoint(x: 88, y: 76)], color: .coral, width: 4, text: pinNote, number: 1)
        ])
        #expect(edits.save(for: url))
        return url
    }

    @Test func oneClickSendOnCardAndExpandedStackAutoDismissesAndRespectsOption() async throws {
        Outside.makeInert()
        let bridge = try await ConnectedTestHub()
        defer { bridge.hub.stop() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let store = ShotStore()
        store.animates = false
        let firstURL = try makeCapture(bridge.folder, name: "Screenshot 1", pinNote: "Tighten card padding",
                                       created: Date(timeIntervalSince1970: 100))
        let secondURL = try makeCapture(bridge.folder, name: "Screenshot 2", pinNote: "Align header baseline",
                                        created: Date(timeIntervalSince1970: 200))
        let thirdURL = try makeCapture(bridge.folder, name: "Screenshot 3", pinNote: "Check dark border",
                                       created: Date(timeIntervalSince1970: 300))
        store.add(firstURL, created: Date(timeIntervalSince1970: 100))
        store.add(secondURL, created: Date(timeIntervalSince1970: 200))
        store.add(thirdURL, created: Date(timeIntervalSince1970: 300))
        let top = try #require(store.shots.first)

        // 1. Hold Option (keep: true): sends in 1 click, copies prompt, marks usage, flashes Sent, keeps card on stack.
        let keptResult = await SendToAI.deliver(
            shots: [top],
            connect: { bridge.client },
            store: bridge.hub.store,
            board: board
        )
        guard case .sent(let keptReceipt) = keptResult.outcome else {
            Issue.record("Expected 1-click send to succeed, got \(keptResult.outcome)")
            return
        }
        #expect(keptReceipt.batchId == "#1")
        #expect(board.string(forType: .string) == keptReceipt.prompt)
        #expect(Usage.read(top.url).sentToAI != nil)
        store.finish([top], message: "Sent", keep: true)
        #expect(top.toast == Toast(text: "Sent", kind: .done))
        try await Task.sleep(for: .milliseconds(Int(ShotStore.finishDelay * 1000) + 120))
        #expect(store.shots.count == 3 && store.shots.first === top)

        // 2. Normal 1-click Send on ShotCard (keep: false): flashes Sent and auto-dismisses after finishDelay.
        let singleResult = await SendToAI.deliver(
            shots: [top],
            connect: { bridge.client },
            store: bridge.hub.store,
            board: board
        )
        guard case .sent(let singleReceipt) = singleResult.outcome else {
            Issue.record("Expected 1-click send to succeed, got \(singleResult.outcome)")
            return
        }
        #expect(singleReceipt.batchId == "#2")
        #expect(board.string(forType: .string) == singleReceipt.prompt)
        store.finish([top], message: "Sent", keep: false)
        #expect(top.toast == Toast(text: "Sent", kind: .done))
        try await Task.sleep(for: .milliseconds(Int(ShotStore.finishDelay * 1000) + 120))
        #expect(store.shots.count == 2)
        #expect(store.recent.first === top)

        // 3. ExpandedStack 1-click Send All: sends oldest-first, flashes Sent 2, auto-dismisses all sent shots.
        store.toggleExpanded()
        #expect(store.expanded)
        let allStills = store.stillsOldestFirst
        #expect(allStills.map(\.url) == [firstURL, secondURL])
        let allResult = await SendToAI.deliver(
            shots: allStills,
            connect: { bridge.client },
            store: bridge.hub.store,
            board: board
        )
        guard case .sent(let allReceipt) = allResult.outcome else {
            Issue.record("Expected Send All to succeed, got \(allResult.outcome)")
            return
        }
        #expect(allReceipt.batchId == "#3")
        store.finish(allStills, message: "Sent \(allStills.count)", keep: false)
        #expect(allStills.allSatisfy { $0.toast == Toast(text: "Sent 2", kind: .done) })
        try await Task.sleep(for: .milliseconds(Int(ShotStore.finishDelay * 1000) + 120))
        #expect(store.shots.isEmpty)
        #expect(!store.expanded)
        #expect(store.recent.count == 3)

        // 4. Unpaired/offline 1-click Send falls back cleanly to local copy + queue (never fails silently).
        let fallbackFolder = try TempFolder()
        let fallbackStore = LocalInboxStore(directory: fallbackFolder.url.appendingPathComponent(".foveo"))
        let offlineResult = await SendToAI.deliver(
            shots: [top],
            connect: { throw BridgeError.unreachable },
            readyLocal: { throw BridgeError.unreachable },
            store: fallbackStore,
            board: board
        )
        #expect(offlineResult.outcome == .copiedFallback(queued: true))
        #expect(board.data(forType: .png) != nil)
        #expect(board.string(forType: .string)?.contains("Check dark border") == true)

        // 5. Configured local agent with zero recent MCP pings still sends directly (no .copiedFallback!).
        let idleFolder = try TempFolder()
        let idleHub = LocalHub(directory: idleFolder.url.appendingPathComponent(".foveo"))
        let idleURL = try await idleHub.start()
        defer { idleHub.stop() }
        let idleClient = try BridgeClient(url: idleURL, manualToken: "", config: idleHub.store.config)
        let configuredResult = await SendToAI.deliver(
            shots: [top],
            connect: { idleClient },
            hasConfiguredLocalAgent: { _ in true },
            store: idleHub.store,
            board: board
        )
        guard case .sent(let configuredReceipt) = configuredResult.outcome else {
            Issue.record("Expected configured local agent to send directly, got \(configuredResult.outcome)")
            return
        }
        #expect(configuredReceipt.batchId == "#1")
        #expect(SendHUD.message(for: configuredReceipt.batchId) == "Sent #1 · Prompt copied (⌘V)")

        // 6. Zero connected clients AND zero configured local agents falls back cleanly.
        let unconfiguredResult = await SendToAI.deliver(
            shots: [top],
            connect: { idleClient },
            hasConfiguredLocalAgent: { _ in false },
            store: idleHub.store,
            board: board
        )
        #expect(unconfiguredResult.outcome == .copiedFallback(queued: true))
    }

    @Test func popoverChevronSendWithTargetAndNoteAutoDismissesSentShots() async throws {
        Outside.makeInert()
        let bridge = try await ConnectedTestHub()
        defer { bridge.hub.stop() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let store = ShotStore()
        store.animates = false
        let url = try makeCapture(bridge.folder, name: "Chevron Shot", pinNote: "Fix button contrast")
        store.add(url)
        let shot = try #require(store.shots.first)

        let target = BridgeTarget(id: "thread-mac-ux", name: "Mac UX Thread")
        let session = SendPopover.Session(shots: [shot]) { bridge.client }
        session.state = .connected([target])
        session.target = target

        let presentation = SendPresentation()
        presentation.onSent = { shots, keep in
            store.finish(shots, message: "Sent", keep: keep)
        }
        presentation.prepare(session) {}

        let outcome = await session.deliver(
            note: "Please verify both light and dark appearance.",
            target: target,
            store: bridge.hub.store,
            board: board
        )
        guard case .sent(let receipt) = outcome else {
            Issue.record("Expected popover send to succeed, got \(outcome)")
            return
        }
        presentation.onSent?([shot], false)
        #expect(receipt.batchId == "#1")
        #expect(board.string(forType: .string) == receipt.prompt)
        let stored = try bridge.hub.store.read().matching(["batchId": "#1", "status": "all"])
        let batch = try #require(stored.batches["#1"])
        #expect(batch.string("batchNote") == "Please verify both light and dark appearance.")
        #expect(batch.string("targetId") == "thread-mac-ux")
        #expect(batch.string("targetName") == "Mac UX Thread")

        try await Task.sleep(for: .milliseconds(Int(ShotStore.finishDelay * 1000) + 120))
        #expect(store.shots.isEmpty)
        #expect(store.recent.first === shot)
    }

    @Test func oneClickSendRoutesToTheThreadLastPickedForThisHub() async throws {
        Outside.makeInert()
        let bridge = try await ConnectedTestHub()
        defer { bridge.hub.stop() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let preferences = try TestPreferences.make()
        defer { preferences.remove() }
        let hub = bridge.url.absoluteString

        // Nothing picked yet: 1-click goes to the Inbox only.
        #expect(SendToAI.oneClickTarget(for: .editor, hub: hub, defaults: preferences.defaults) == nil)

        // Picking a thread in the Send popover remembers it for this Hub (any spelling of the address).
        let target = BridgeTarget(id: "thread-polish", name: "Polish pass")
        TargetMemory.remember(target, for: hub + "/", defaults: preferences.defaults)
        #expect(TargetMemory.remembered(for: hub.uppercased(), defaults: preferences.defaults) == target)
        #expect(TargetMemory.remembered(for: "https://other.example.ts.net", defaults: preferences.defaults) == nil)
        for placement in [SendToAI.Placement.editor, .card, .header, .library, .tile] {
            #expect(SendToAI.oneClickTarget(for: placement, hub: hub, defaults: preferences.defaults) == target)
        }
        // Inbox resends keep their own routing.
        #expect(SendToAI.oneClickTarget(for: .inbox, hub: hub, defaults: preferences.defaults) == nil)

        // The remembered thread survives a relaunch (fresh read of the same defaults) and reaches the Hub.
        let reread = try #require(UserDefaults(suiteName: preferences.name))
        let routed = SendToAI.oneClickTarget(for: .editor, hub: hub, defaults: reread)
        #expect(routed == target)
        let url = try makeCapture(bridge.folder, name: "Routed Shot", pinNote: "Fix the hover state")
        let result = await SendToAI.deliver(shots: [Shot(url: url)], target: routed, connect: { bridge.client },
                                            store: bridge.hub.store, board: board)
        guard case .sent(let receipt) = result.outcome else {
            Issue.record("Expected 1-click send to succeed, got \(result.outcome)")
            return
        }
        let stored = try bridge.hub.store.read().matching(["batchId": receipt.batchId, "status": "all"])
        let batch = try #require(stored.batches[receipt.batchId])
        #expect(batch.string("targetId") == "thread-polish")
        #expect(batch.string("targetName") == "Polish pass")
        #expect(SendHUD.message(for: receipt.batchId, target: target.name).contains("Polish pass"))

        // Choosing "Inbox only" clears the memory again.
        TargetMemory.remember(nil, for: hub, defaults: preferences.defaults)
        #expect(SendToAI.oneClickTarget(for: .editor, hub: hub, defaults: preferences.defaults) == nil)
    }

    private let old = BridgeTarget(id: "thread-old", name: "Old project")
    private static let listed = ##"{"enabled":true,"targets":[{"id":"thread-old","name":"Old project"}]}"##
    private static let missing = ##"{"enabled":true,"targets":[{"id":"thread-new","name":"New project"}]}"##
    private static let unknown = ##"{"enabled":true,"targets":[],"error":"Targets webhook timed out"}"##
    private static let empty = ##"{"enabled":false,"targets":[]}"##
    private static let went = ##"{"batchId":"#34","prompt":"p","dispatched":true,"targetName":"Old project"}"##
    private static let refused = ##"{"batchId":"#34","prompt":"p","dispatched":false,"dispatchReason":"That project is gone."}"##

    /// One press of Send against a Hub with these answers. `called` is what makes a card or window say Sent.
    private func pressSend(targets: String, receipt: String) async throws
        -> (result: SendToAI.Direct, called: Int, posted: Int, resolved: Int) {
        Outside.makeInert()
        let hub = try AnsweringHub(targets: targets, receipt: receipt)
        defer { hub.listener.cancel() }
        let client = try BridgeClient(url: try await hub.start(), manualToken: UUID().uuidString)
        let folder = try TempFolder()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let shot = Shot(url: try makeCapture(folder, name: "Gone", pinNote: "Move this"))
        var called = 0, resolved = 0
        let result = await SendToAI.sendDirect(
            [shot], to: old, keep: false, connect: { resolved += 1; return client },
            store: LocalInboxStore(directory: folder.url.appendingPathComponent(".foveo")), board: board
        ) { _, _ in called += 1 }
        return (result, called, hub.batches, resolved)
    }

    @Test func aPlaceTheHubNoLongerListsStopsTheSend() async throws {
        let press = try await pressSend(targets: Self.missing, receipt: Self.went)
        guard case .gone(let session) = press.result else { Issue.record("Expected gone, got \(press.result)"); return }
        #expect(press.called == 0 && press.posted == 0)
        // The window opens with this answer. Asking again could fail, and then it would copy and queue unasked.
        #expect(session.goneTarget == "Old project" && session.canSend && session.shots.count == 1)
        guard case .connected(let targets) = session.state else { Issue.record("Expected a list, got \(session.state)"); return }
        #expect(targets.map(\.name) == ["New project"])
    }

    @Test func aListedPlaceIsSent() async throws {
        let press = try await pressSend(targets: Self.listed, receipt: Self.went)
        guard case .saved(let receipt) = press.result else { Issue.record("Expected saved, got \(press.result)"); return }
        #expect(receipt.arrived(at: old) && press.called == 1 && press.posted == 1)
        // Settings can move to another Hub meanwhile: the one that was asked is the one that is sent to.
        #expect(press.resolved == 1)
    }

    /// The Hub answers a failed lookup with an empty list and an error. The place may well be there.
    @Test func aListThatCouldNotBeReadLeavesItToTheSend() async throws {
        let press = try await pressSend(targets: Self.unknown, receipt: Self.went)
        guard case .saved(let receipt) = press.result else { Issue.record("Expected saved, got \(press.result)"); return }
        #expect(receipt.arrived(at: old) && press.called == 1 && press.posted == 1)
        // A Hub that can't be asked at all isn't proof either.
        let unpaired = SendPopover.Session(shots: []) { throw BridgeError.unreachable }
        #expect(await !unpaired.isGone(old))
    }

    /// It can go between the look and the send. The batch is kept, and nothing says it was sent.
    @Test func aRefusedSendNeverSaysSent() async throws {
        let press = try await pressSend(targets: Self.listed, receipt: Self.refused)
        guard case .saved(let receipt) = press.result else { Issue.record("Expected saved, got \(press.result)"); return }
        #expect(!receipt.arrived(at: old) && press.posted == 1)
        #expect(press.called == 0)
        #expect(SendHUD.message(for: receipt.batchId, target: old.name, arrived: false)
                == "Saved #34, not sent to Old project · Prompt copied (⌘V)")
    }

    @Test(arguments: [true, false])
    func thePopoverKeepsARefusalReadableAndNeverSaysSent(_ hasCallback: Bool) async throws {
        Outside.makeInert()
        let hub = try AnsweringHub(targets: Self.listed, receipt: Self.refused)
        defer { hub.listener.cancel() }
        let client = try BridgeClient(url: try await hub.start(), manualToken: UUID().uuidString)
        let folder = try TempFolder()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let shot = Shot(url: try makeCapture(folder, name: "Refused", pinNote: "Move this"))
        let session = SendPopover.Session(shots: [shot]) { client }
        guard case .sent(let receipt) = await session.deliver(target: old, board: board) else {
            Issue.record("Expected the Hub to take the batch")
            return
        }
        guard case .refused(let message) = session.state else { Issue.record("Expected refused, got \(session.state)"); return }
        #expect(message == "Saved to your Inbox, not sent. That project is gone. The prompt is copied.")
        var called = 0, dismissed = 0, waits: [Double] = []
        await session.close(after: receipt, target: old, keep: false, dismiss: { dismissed += 1 },
                            onSent: hasCallback ? { _, _ in called += 1 } : nil, wait: { waits.append($0) })
        #expect(waits == [5])
        #expect(called == 0 && dismissed == 1)
    }

    /// With nobody connected here the popover copies and queues by itself, but not before it has said what's gone.
    @Test func aGoneThreadIsNamedBeforeAnythingIsCopied() async throws {
        Outside.makeInert()
        let hub = try AnsweringHub(targets: Self.empty, receipt: Self.went)
        defer { hub.listener.cancel() }
        let client = try BridgeClient(url: try await hub.start(), manualToken: UUID().uuidString)
        let session = SendPopover.Session(shots: []) { client }
        #expect(try await session.look(remembered: old, hasConfiguredLocalAgent: { _ in false }))
        #expect(session.goneTarget == "Old project" && session.canSend && hub.batches == 0)

        let nothingPicked = SendPopover.Session(shots: []) { client }
        #expect(try await !nothingPicked.look(remembered: nil, hasConfiguredLocalAgent: { _ in false }))
    }

    @Test func aListThatCouldNotBeReadNamesNothingAsGone() async throws {
        Outside.makeInert()
        let hub = try AnsweringHub(targets: Self.unknown, receipt: Self.went)
        defer { hub.listener.cancel() }
        let client = try BridgeClient(url: try await hub.start(), manualToken: UUID().uuidString)
        let session = SendPopover.Session(shots: []) { client }
        #expect(try await session.look(remembered: old, hasConfiguredLocalAgent: { _ in true }))
        #expect(session.goneTarget == nil)
    }

    @Test func standaloneEditorSendSavesEditsDismissesShotFromStackAndClosesWindow() async throws {
        Outside.makeInert()
        let bridge = try await ConnectedTestHub()
        defer { bridge.hub.stop() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let shared = ShotStore.shared
        let previousAnimates = shared.animates
        shared.animates = false
        defer {
            shared.clearAll()
            shared.animates = previousAnimates
        }

        let url = try makeCapture(bridge.folder, name: "Standalone Editor", pinNote: "Original note")
        shared.add(url)
        let stackShot = try #require(shared.shots.first { $0.url == url })
        let model = try #require(EditorModel(shot: stackShot))
        let controller = EditorWindowController(model: model)
        let window = try #require(controller.window)

        var closed = false
        let closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { _ in closed = true }
        defer { NotificationCenter.default.removeObserver(closeObserver) }

        var returnedToPID: pid_t?
        controller.returnTo = NSRunningApplication.current
        controller.activateReturnApp = { app in returnedToPID = app.processIdentifier }

        // Simulate an active uncommitted floating pin note edit right when the user presses Send / ⌘↩.
        let pinID = try #require(model.markup.pins.first?.id)
        controller.canvas.frame = CGRect(x: 0, y: 0, width: 640, height: 420)
        controller.canvas.beginEditing(pinID, isNew: false)
        controller.canvas.textEdit?.field.stringValue = "Committed on 1-click editor send"

        let outcome = await controller.sendNow(
            connect: { bridge.client },
            store: bridge.hub.store,
            board: board
        )
        guard case .sent(let receipt) = outcome else {
            Issue.record("Expected standalone editor send to succeed, got \(String(describing: outcome))")
            return
        }
        // Let the queued returnTo activation block drain on the main actor.
        await Task.yield()

        #expect(closed)
        #expect(!shared.shots.contains { $0.url.standardizedFileURL == url.standardizedFileURL })
        #expect(Markup.load(for: url)?.pins.first?.text == "Committed on 1-click editor send")
        #expect(board.string(forType: .string) == receipt.prompt)
        let storedPins = try bridge.hub.store.read().matching(["batchId": receipt.batchId, "status": "all"]).pins
        #expect(storedPins.first?.string("note") == "Committed on 1-click editor send")
        if !NSApp.windows.contains(where: { $0 !== window && $0.isVisible && $0.canBecomeMain }) {
            #expect(returnedToPID == NSRunningApplication.current.processIdentifier)
        }
    }

    @Test func inlineStudioEditorSendSavesEditsDismissesStackAndReturnsEditorToNil() async throws {
        Outside.makeInert()
        let bridge = try await ConnectedTestHub()
        defer { bridge.hub.stop() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let preferences = try TestPreferences.make()
        defer { preferences.remove() }

        let shared = ShotStore.shared
        shared.animates = false
        defer { shared.clearAll() }

        let url = try makeCapture(bridge.folder, name: "Inline Studio Shot", pinNote: "Before inline edit")
        shared.add(url)

        let state = StudioState(defaults: preferences.defaults)
        state.navigate(.inbox)
        // Open using a distinct Shot instance (matching Library / AI Inbox "Open in Editor").
        state.edit(Shot(url: url))
        let canvas = try #require(state.editor)
        let pinID = try #require(canvas.model.markup.pins.first?.id)
        canvas.model.updateNote(pinID, text: "Saved from inline Studio send")

        let outcome = await state.sendNow(
            connect: { bridge.client },
            store: bridge.hub.store,
            board: board
        )
        guard case .sent(let receipt) = outcome else {
            Issue.record("Expected inline Studio editor send to succeed, got \(String(describing: outcome))")
            return
        }
        #expect(state.editor == nil)
        #expect(state.page == .inbox)
        #expect(!shared.shots.contains { $0.url.standardizedFileURL == url.standardizedFileURL })
        #expect(Markup.load(for: url)?.pins.first?.text == "Saved from inline Studio send")
        #expect(board.string(forType: .string) == receipt.prompt)
        let storedPins = try bridge.hub.store.read().matching(["batchId": receipt.batchId, "status": "all"]).pins
        #expect(storedPins.first?.string("note") == "Saved from inline Studio send")
    }

    @Test func studioInboxExposesCopyPromptOnResolvedRowsAndSendAgainRefreshesLive() async throws {
        Outside.makeInert()
        let bridge = try await ConnectedTestHub()
        defer { bridge.hub.stop() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let captureURL = try makeCapture(bridge.folder, name: "Inbox Capture", pinNote: "Initial pin note")
        let shot = Shot(url: captureURL)

        // Submit initial Mac batch (#1) and mark it resolved.
        let firstSend = await SendToAI.deliver(
            shots: [shot],
            connect: { bridge.client },
            store: bridge.hub.store,
            board: board
        )
        guard case .sent(let firstReceipt) = firstSend.outcome else {
            Issue.record("Expected initial send to succeed")
            return
        }
        #expect(firstReceipt.batchId == "#1")
        _ = try bridge.hub.store.resolve(["batchId": "#1"])

        let activity = InboxActivity()
        activity.destination = bridge.url.absoluteString
        await activity.refreshNow { bridge.client }
        let resolvedMacBatch = try #require(activity.recent.first)
        #expect(resolvedMacBatch.status == .resolved)

        let items = LibraryIndex.scan(
            roots: [bridge.folder.url],
            libraryRoot: bridge.folder.url,
            saveFolder: bridge.folder.url,
            usedDays: 3,
            untouchedDays: 14
        )
        let macCaptures = activity.captures(for: resolvedMacBatch, in: items)
        #expect(macCaptures.count == 1)

        // Resolved Mac row exposes Send Again, Copy Prompt, and Open in Editor.
        let macActions = StudioInbox.actions(for: resolvedMacBatch, captures: macCaptures)
        #expect(macActions == .init(hasCopyPrompt: true, hasSendAgain: true, hasOpenInEditor: true, extraCaptureCount: 0))

        // Resolved browser-only row (no local Mac captures) still exposes Copy Prompt.
        let resolvedBrowserBatch = BatchSummary(
            batchId: "#99",
            status: .resolved,
            readBy: "claude-code",
            readAt: nil,
            prompt: "Check Foveo batch #99 (get_pins).",
            pinCount: 3,
            createdAt: Date().ISO8601Format(),
            title: "Settings — Web App"
        )
        let browserActions = StudioInbox.actions(for: resolvedBrowserBatch, captures: [])
        #expect(browserActions == .init(hasCopyPrompt: true, hasSendAgain: false, hasOpenInEditor: false, extraCaptureCount: 0))

        // Update saved markup on disk, then trigger Send Again from StudioInbox.
        let updatedMarkup = Markup(items: [
            Annotation(tool: .counter, points: [CGPoint(x: 120, y: 90)], color: .coral, width: 4,
                       text: "Updated note for Send Again", number: 1)
        ])
        #expect(updatedMarkup.save(for: captureURL))

        let resendOutcome = await StudioInbox.resend(
            captures: macCaptures,
            activity: activity,
            connect: { bridge.client },
            store: bridge.hub.store,
            board: board
        )
        guard case .sent(let resentReceipt) = resendOutcome else {
            Issue.record("Expected Send Again to succeed, got \(resendOutcome)")
            return
        }
        #expect(resentReceipt.batchId == "#2")
        #expect(board.string(forType: .string) == resentReceipt.prompt)
        #expect(activity.recent.first?.batchId == "#2")
        #expect(activity.recent.first?.status == .queued)
        let resentPins = try bridge.hub.store.read().matching(["batchId": "#2", "status": "all"]).pins
        #expect(resentPins.first?.string("note") == "Updated note for Send Again")
    }

    @Test func menuBarCopyFlashesCopiedAndAutoCloses() async throws {
        Outside.makeInert()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let activity = InboxActivity()
        activity.online = true
        activity.clients = ["Claude Code"]
        let open = BatchSummary(
            batchId: "#7",
            status: .queued,
            readBy: nil,
            readAt: nil,
            prompt: "Check Foveo batch #7 (get_pins).",
            pinCount: 2,
            createdAt: Date().ISO8601Format()
        )
        activity.recent = [open]

        var copiedID: String?
        var closed = false
        let task = MenuBarPanel.copyAndScheduleClose(
            open,
            to: board,
            setCopied: { copiedID = $0 },
            close: { closed = true }
        )
        #expect(copiedID == open.id)
        #expect(!closed)
        #expect(board.string(forType: .string) == open.prompt)

        await task.value
        #expect(closed)
        #expect(copiedID == nil)
    }
}
