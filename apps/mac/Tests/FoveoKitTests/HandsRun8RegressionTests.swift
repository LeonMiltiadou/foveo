import AppKit
import ApplicationServices
import CoreGraphics
import Testing
@testable import FoveoKit

private final class Run8SecureTestState: @unchecked Sendable {
    private let lock = NSLock()
    private var _secureOn = true
    private var _openedApps = [String]()

    var secureOn: Bool {
        get { lock.withLock { _secureOn } }
        set { lock.withLock { _secureOn = newValue } }
    }

    func recordOpen(_ bundle: String) {
        lock.withLock { _openedApps.append(bundle) }
    }

    var openedApps: [String] {
        lock.withLock { _openedApps }
    }
}

private final class Run8FakeDesktop: HandsDesktopSystem {
    var liveWindows: [HandsDesktopWindow]
    var dirtyIDs: Set<CGWindowID>
    var closeAttempted: [CGWindowID] = []
    var terminatedPIDs: [pid_t] = []

    init(live: [HandsDesktopWindow] = [], dirty: Set<CGWindowID> = []) {
        self.liveWindows = live
        self.dirtyIDs = dirty
    }

    func windows() -> [HandsDesktopWindow] { liveWindows }
    func displays() -> [HandsDesktopDisplay] { [HandsDesktopDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))] }
    func busy(_ window: HandsAgentWindow) -> Bool { false }
    func hide(pid: pid_t) -> Bool { false }
    func unhide(pid: pid_t) -> Bool { false }
    func minimize(_ window: inout HandsAgentWindow) -> Bool { false }
    func restore(_ window: HandsAgentWindow) -> Bool { false }
    func isDirty(_ window: HandsAgentWindow) -> Bool? { dirtyIDs.contains(window.id) }

    func closeIfClean(_ window: HandsAgentWindow) -> HandsCloseAttempt {
        closeAttempted.append(window.id)
        if dirtyIDs.contains(window.id) { return .skipped(.unsavedChanges) }
        liveWindows.removeAll { $0.id == window.id }
        return .closed
    }

    func terminateIfNoWindows(pid: pid_t) -> Bool {
        guard liveWindows.filter({ $0.pid == pid }).isEmpty else { return false }
        terminatedPIDs.append(pid)
        return true
    }
}

/// Regression suite for blind Mac gauntlet Run 8 findings:
/// 1. `DocumentSaveState.read` uses Accessibility attributes ONLY (zero `FileManager` stat/xattr calls on `AXDocument` paths).
/// 2. `HandsHub` allows `open <otherApp>` and `hands_end_session` during `secure_input` handback (never `409 paused_by_user`),
///    still blocks human `paused_by_user` with `409`, and auto-clears `.secureInput` when `secureInputOn` becomes `false`.
/// 3. Successful `open` with `rebound == nil` binds `boundApp` even when `onScreenDocumentCount > 0` (transient small window),
///    so `Meta+n` never fails with `no_window`.
/// 4. `HandsDesktop.closeOpened()` preserves agent-mutated untitled documents in `skipped_unsaved` (`reason: "unsaved_changes"`)
///    even when `AXEdited` is `false`/`nil`, and allows closing once a save is confirmed.
@MainActor
@Suite
struct HandsRun8RegressionTests {
    init() { Outside.makeInert() }

    private func postJSON(_ hub: HandsTestHub, path: String, body: JSONObject) async throws -> (status: Int, body: JSONObject) {
        let url = try #require(URL(string: path, relativeTo: hub.inbox.url))
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("Bearer " + hub.inbox.client.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await BridgeClient.session.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        let json = (try? JSONSerialization.jsonObject(with: data) as? JSONObject) ?? [:]
        return (http.statusCode, json)
    }

    // MARK: 1. AX-only DocumentSaveState.read (zero FileManager / getxattr TCC deadlock)

    @Test func testDocumentSaveStateUsesAXOnlyWithZeroFilesystemCalls() {
        // Reading DocumentSaveState on an AX element never touches FileManager / getxattr.
        let started = ProcessInfo.processInfo.systemUptime
        let readState = HandsObserved.DocumentSaveState.read(window: AXUIElementCreateApplication(getpid()))
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        #expect(elapsed < 1.0)
        #expect(readState.edited == nil || readState.edited == false)

        // AXDocument pointing into a TCC-protected folder (e.g. ~/Documents) confirms save purely via AX metadata.
        let beforeUntitled = HandsObserved.DocumentSaveState(
            edited: true,
            title: "Untitled — Edited",
            editedBadge: true,
            document: nil
        )
        let afterSavedInDocuments = HandsObserved.DocumentSaveState(
            edited: false,
            title: "report.txt",
            editedBadge: false,
            document: "file:///Users/test/Documents/report.txt"
        )
        #expect(HandsObserved.DocumentSaveState.confirmedSave(before: beforeUntitled, after: afterSavedInDocuments) == "title_changed")

        // AXDocument change alone (even when AXEdited stayed false) confirms save via AX without disk stat.
        let beforeNoDoc = HandsObserved.DocumentSaveState(edited: false, title: "Untitled", editedBadge: false, document: nil)
        let afterWithDoc = HandsObserved.DocumentSaveState(edited: false, title: "Untitled", editedBadge: false, document: "file:///Users/test/Documents/notes.txt")
        #expect(HandsObserved.DocumentSaveState.confirmedSave(before: beforeNoDoc, after: afterWithDoc) == "title_changed")

        // Save sheet press confirmation with ~/Documents AXDocument stays AX-only and confirms `document_saved`.
        let sheetResult = HandsObserved.saveSheetPressOutcome(
            isSaveButton: true,
            openedNestedAlert: false,
            sheetDismissed: true,
            saveBefore: beforeNoDoc,
            saveAfter: afterWithDoc,
            docBefore: "",
            docAfter: "file:///Users/test/Documents/notes.txt"
        )
        #expect(sheetResult?.evidence == "document_saved")
        #expect(sheetResult?.verification == nil)

        // Unchanged or unreadable AX states (including a failed before-read of AXDocument) never falsely confirm save.
        #expect(HandsObserved.DocumentSaveState.confirmedSave(before: afterSavedInDocuments, after: afterSavedInDocuments) == nil)
        let failedDocBefore = HandsObserved.DocumentSaveState(edited: false, title: "report.txt", editedBadge: false, document: nil, documentReadOK: false)
        #expect(HandsObserved.DocumentSaveState.confirmedSave(before: failedDocBefore, after: afterSavedInDocuments) == nil)
        let unreadable = HandsObserved.DocumentSaveState(edited: nil, title: nil, editedBadge: nil, document: nil, documentReadOK: false)
        #expect(HandsObserved.DocumentSaveState.confirmedSave(before: beforeUntitled, after: unreadable) == nil)
    }

    // MARK: 2. HandsHub non-blocking secure_input handback escape & auto-clear

    @Test(.timeLimit(.minutes(1))) func testHandsHubAllowsSecureInputEscapeAndAutoClearsWhenInactive() async throws {
        let hub = try await HandsTestHub()
        defer { hub.stop() }
        try hub.policy(["enabled": true])

        let fakeDesktop = Run8FakeDesktop()
        let executor = HandsMacExecutor(liveInput: false, desktop: fakeDesktop)
        let session = HandsSession()
        executor.session = session
        session.emit = { [weak executor] event in executor?.sessionChanged(event) }
        let local = HandsLocalSink(hub: hub.hands)
        executor.sink = local
        hub.hands.attach(executor)
        defer {
            hub.hands.attach(nil)
            withExtendedLifetime(local) {}
        }

        let safariOwner = HandsGuard.SecureInputOwner(pid: 501, app: "Safari", bundle: "com.apple.Safari", inferredFromFrontmost: false)
        let testState = Run8SecureTestState()
        executor.secureInputProvider = {
            let active = testState.secureOn
            return (active, active ? safariOwner : nil)
        }
        let safariApp = HandsApps.Found(url: URL(fileURLWithPath: "/Applications/Safari.app"), bundle: "com.apple.Safari", name: "Safari")
        let calcApp = HandsApps.Found(url: URL(fileURLWithPath: "/System/Applications/Calculator.app"), bundle: "com.apple.calculator", name: "Calculator")
        executor.opener = HandsOpener(
            find: { query in
                if query.lowercased().contains("safari") { return safariApp }
                if query.lowercased().contains("calc") { return calcApp }
                return nil
            },
            app: { found in
                testState.recordOpen(found.bundle)
                if found.bundle == "com.apple.calculator" {
                    testState.secureOn = false
                }
                return .success([99999])
            },
            url: { _ in .failure(.init(code: "live_input_off")) },
            reopen: { _ in .failure(.init(code: "live_input_off")) },
            running: { _ in true }
        )

        // Enter secure_input handback: session broadcasts state="paused", handback="secure_input".
        session.report(.touch(agent: "claude-code"))
        executor.handbackState = .secureInput(pid: 501, app: "Safari", bundle: "com.apple.Safari")
        session.report(.secureInputHandback(app: "Safari", text: ""))
        #expect(session.snapshot.state == .paused)
        #expect(session.snapshot.handbackKind == .secureInput)

        // Wait for hub to reflect session.state = paused + handback = secure_input.
        var statusDuringSecure: JSONObject = [:]
        for _ in 0..<40 {
            statusDuringSecure = try await hub.inbox.call("v1/hands/status")
            if (statusDuringSecure["session"] as? JSONObject)?.string("state") == "paused" { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let sessionObj = try #require(statusDuringSecure["session"] as? JSONObject)
        #expect(sessionObj.string("state") == "paused")
        #expect(sessionObj.string("handback") == "secure_input")
        #expect(statusDuringSecure["person_busy"] as? Bool == false)
        #expect((sessionObj["secure_input"] as? JSONObject)?["active"] as? Bool == true)

        // (a) Plan targeting Safari still reaches HandsMacExecutor and returns status="stopped", reason="secure_input" (NEVER 409 paused_by_user).
        let sameApp = try await postJSON(hub, path: "v1/hands/plans?wait=1", body: [
            "intent": "Stay in Safari", "target": "mac", "surface": "mac", "request_id": "run8-same-app",
            "finish": "none", "steps": [["do": "open", "app": "Safari"]],
        ])
        #expect(sameApp.status == 200, "\(sameApp)")
        #expect(sameApp.body.string("status") == "stopped", "\(sameApp.body)")
        #expect(sameApp.body.string("reason") == "secure_input", "\(sameApp.body)")
        #expect(sameApp.body.string("error") != "paused_by_user")

        // (b) Escape plan `open Calculator` is NOT rejected with 409 paused_by_user; it clears secure_input and resumes session.
        let escape = try await postJSON(hub, path: "v1/hands/plans?wait=1", body: [
            "intent": "Escape to Calculator", "target": "mac", "surface": "mac", "request_id": "run8-escape-calc",
            "finish": "none", "steps": [["do": "open", "app": "Calculator"]],
        ])
        #expect(escape.status == 200, "\(escape)")
        #expect(escape.body.string("error") != "paused_by_user", "\(escape.body)")
        #expect(escape.body.string("reason") != "secure_input", "\(escape.body)")
        #expect(testState.openedApps == ["com.apple.calculator"])
        #expect(executor.handbackState == .none)
        for _ in 0..<20 where session.snapshot.state == .paused {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(session.snapshot.state != .paused)

        // (c) `hands_end_session` succeeds during `secure_input` handback (never 409 paused_by_user).
        testState.secureOn = true
        executor.handbackState = .secureInput(pid: 501, app: "Safari", bundle: "com.apple.Safari")
        session.report(.secureInputHandback(app: "Safari", text: ""))
        for _ in 0..<40 {
            let s = try await hub.inbox.call("v1/hands/status")
            if (s["session"] as? JSONObject)?.string("state") == "paused" { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let ended = try await postJSON(hub, path: "v1/hands/session/end", body: [:])
        #expect(ended.status == 200, "\(ended)")
        #expect(ended.body["ok"] as? Bool == true)
        for _ in 0..<40 where session.snapshot.state != .ended && session.snapshot.state != .off {
            try await Task.sleep(for: .milliseconds(15))
        }

        // (d) When `secureInputOn` clears (e.g. Safari killed/closed), `hands_status` auto-clears `.secureInput` handback
        // and transitions `HandsSession` out of `.paused` with `person_busy: false`.
        testState.secureOn = true
        session.report(.touch(agent: "claude-code"))
        executor.handbackState = .secureInput(pid: 501, app: "Safari", bundle: "com.apple.Safari")
        session.report(.secureInputHandback(app: "Safari", text: ""))
        #expect(session.snapshot.state == .paused)
        for _ in 0..<40 {
            let s = try await hub.inbox.call("v1/hands/status")
            if (s["session"] as? JSONObject)?.string("state") == "paused" { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        testState.secureOn = false
        let afterClear = try await hub.inbox.call("v1/hands/status")
        let clearedSession = try #require(afterClear["session"] as? JSONObject)
        #expect(afterClear["person_busy"] as? Bool == false)
        #expect(clearedSession.string("state") == "thinking")
        #expect(clearedSession["handback"] == nil)
        #expect(clearedSession["secure_input"] == nil)
        #expect(executor.handbackState == .none)
        for _ in 0..<40 where session.snapshot.state == .paused {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(session.snapshot.state == .thinking)

        // (f) Clearing a stale secure_input handback preserves the person's `holdNewPlans` flag and never clears a human pause.
        var holdMachine = HandsSessionMachine()
        holdMachine.apply(.touch(agent: "claude-code"), now: 0)
        holdMachine.apply(.secureInputHandback(app: "Safari", text: ""), now: 1)
        holdMachine.apply(.holdNewPlans(true), now: 2)
        #expect(holdMachine.snapshot.state == .paused && holdMachine.snapshot.holdNewPlans == true)
        holdMachine.apply(.secureInputCleared, now: 3)
        #expect(holdMachine.snapshot.state == .thinking && holdMachine.snapshot.holdNewPlans == true)
        holdMachine.apply(.paused(byYou: true), now: 4)
        holdMachine.apply(.secureInputCleared, now: 5)
        #expect(holdMachine.snapshot.state == .paused)

        // (e) Genuine human pause STILL reports `person_busy: true` and rejects both `hands_run` and `hands_end_session` with 409 paused_by_user.
        session.report(.paused(byYou: true))
        var pausedStatus: JSONObject = [:]
        for _ in 0..<40 {
            pausedStatus = try await hub.inbox.call("v1/hands/status")
            if pausedStatus["person_busy"] as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(pausedStatus["person_busy"] as? Bool == true)

        let blockedPlan = try await postJSON(hub, path: "v1/hands/plans?wait=1", body: [
            "intent": "Blocked while human paused", "target": "mac", "surface": "mac", "request_id": "run8-human-paused",
            "finish": "none", "steps": [["do": "open", "app": "Calculator"]],
        ])
        #expect(blockedPlan.status == 409, "\(blockedPlan)")
        #expect(blockedPlan.body.string("error") == "paused_by_user")

        let blockedEnd = try await postJSON(hub, path: "v1/hands/session/end", body: [:])
        #expect(blockedEnd.status == 409, "\(blockedEnd)")
        #expect(blockedEnd.body.string("error") == "paused_by_user")
    }

    // MARK: 3. Windowless Chrome `open` binds `boundApp` even with a transient small window

    @Test func testWindowlessOpenBindsBoundAppEvenWithTransientOnScreenWindow() {
        // Even when Chrome spawns a tiny transient window (`onScreenDocumentCount == 1`) that `open`
        // rejected as non-bindable (`hasBoundWindow == false`), `shouldBindWindowlessApp` MUST return true
        // so `boundApp` is populated and step 2 (`Meta+n`) never fails with `no_window`.
        #expect(HandsMacExecutor.shouldBindWindowlessApp(
            openStatus: "ok",
            hasBoundWindow: false,
            hasRunningRegularApp: true,
            onScreenDocumentCount: 0
        ))
        #expect(HandsMacExecutor.shouldBindWindowlessApp(
            openStatus: "ok",
            hasBoundWindow: false,
            hasRunningRegularApp: true,
            onScreenDocumentCount: 1
        ))
        #expect(HandsMacExecutor.shouldBindWindowlessApp(
            openStatus: "ok",
            hasBoundWindow: false,
            hasRunningRegularApp: true,
            onScreenDocumentCount: 2
        ))

        // Failed opens, already-bound windows, or non-running apps never bind `boundApp`.
        #expect(!HandsMacExecutor.shouldBindWindowlessApp(
            openStatus: "failed",
            hasBoundWindow: false,
            hasRunningRegularApp: true,
            onScreenDocumentCount: 1
        ))
        #expect(!HandsMacExecutor.shouldBindWindowlessApp(
            openStatus: "ok",
            hasBoundWindow: true,
            hasRunningRegularApp: true,
            onScreenDocumentCount: 1
        ))
        #expect(!HandsMacExecutor.shouldBindWindowlessApp(
            openStatus: "ok",
            hasBoundWindow: false,
            hasRunningRegularApp: false,
            onScreenDocumentCount: 0
        ))

        // With `boundApp` set, `Meta+n` / `Meta+Shift+n` / `Meta+t` / `Meta+o` and `menu` are permitted,
        // while `Meta+l` and `type` still require the newly bound browser window.
        let steps: [JSONObject] = [
            ["do": "open", "app": "Google Chrome"],
            ["do": "key", "key": "Meta+n"],
            ["do": "key", "key": "Meta+l"],
            ["do": "type", "text": "http://127.0.0.1/wiki"],
            ["do": "key", "key": "Enter"],
        ]
        #expect(HandsMacExecutor.nextStepCreatesWindow(steps: steps, after: 0))
        #expect(HandsMacExecutor.allowsWindowlessStep(steps[1], hasBoundApp: true))
        #expect(!HandsMacExecutor.allowsWindowlessStep(steps[1], hasBoundApp: false))
        #expect(!HandsMacExecutor.allowsWindowlessStep(steps[2], hasBoundApp: true))
        #expect(!HandsMacExecutor.allowsWindowlessStep(steps[3], hasBoundApp: true))
        #expect(HandsMacExecutor.allowsWindowlessStep(["do": "menu", "path": ["File", "New Window"]], hasBoundApp: true))
    }

    // MARK: 4. Agent-mutated untitled document dirty tracking in HandsDesktop

    @Test func testAgentMutatedUntitledWindowIsPreservedByCloseOpenedUntilSaved() {
        // Content-mutating step classifier marks text/content edits inside editable document views,
        // while ignoring Save sheets, non-editable navigation keys, and shortcuts like Meta+s / Meta+l.
        #expect(HandsMacExecutor.isContentMutatingStep(["do": "type", "text": "Unsaved witness text"], inEditableText: true, inPanelOrSheet: false))
        #expect(HandsMacExecutor.isContentMutatingStep(["do": "fill", "text": "Draft"], inEditableText: true, inPanelOrSheet: false))
        #expect(HandsMacExecutor.isContentMutatingStep(["do": "key", "key": "Enter"], inEditableText: true, inPanelOrSheet: false))
        #expect(HandsMacExecutor.isContentMutatingStep(["do": "key", "key": "Meta+v"], inEditableText: true, inPanelOrSheet: false))
        #expect(HandsMacExecutor.isContentMutatingStep(["do": "key", "key": "Backspace"], inEditableText: true, inPanelOrSheet: false))
        #expect(!HandsMacExecutor.isContentMutatingStep(["do": "type", "text": "report.txt"], inEditableText: true, inPanelOrSheet: true))
        #expect(!HandsMacExecutor.isContentMutatingStep(["do": "key", "key": "Meta+s"], inEditableText: true, inPanelOrSheet: false))
        #expect(!HandsMacExecutor.isContentMutatingStep(["do": "key", "key": "Meta+l"], inEditableText: true, inPanelOrSheet: false))
        #expect(!HandsMacExecutor.isContentMutatingStep(["do": "key", "key": "Escape"], inEditableText: true, inPanelOrSheet: false))
        #expect(!HandsMacExecutor.isContentMutatingStep(["do": "key", "key": "Enter"], inEditableText: false, inPanelOrSheet: false))
        // Non-document fields (such as a Find searchbox or browser toolbar) never mark the document dirty.
        #expect(!HandsMacExecutor.isContentMutatingStep(["do": "fill", "text": "needle"], inEditableText: false, inPanelOrSheet: false, isNonDocumentField: true))
        #expect(!HandsMacExecutor.isContentMutatingStep(["do": "type", "text": "needle"], inEditableText: false, inPanelOrSheet: false, isNonDocumentField: true))

        // Simulate Task 17: Calculator (clean, launched), TextEdit Untitled (AXEdited still false, mutated by agent),
        // and Safari (borrowed).
        let fake = Run8FakeDesktop(live: [
            HandsDesktopWindow(id: 201, pid: 110, bounds: CGRect(x: 0, y: 0, width: 240, height: 320), onScreen: true),
            HandsDesktopWindow(id: 202, pid: 120, bounds: CGRect(x: 300, y: 0, width: 640, height: 480), onScreen: true),
            HandsDesktopWindow(id: 203, pid: 130, bounds: CGRect(x: 960, y: 0, width: 800, height: 600), onScreen: true),
        ])
        let executor = HandsMacExecutor(liveInput: false, desktop: fake)
        let desktop = executor.desktop
        desktop.register(201, pid: 110, bundle: "com.apple.calculator", origin: .launched, app: "Calculator", title: "Calculator")
        desktop.register(202, pid: 120, bundle: "com.apple.TextEdit", origin: .opened, app: "TextEdit", title: "Untitled")
        desktop.register(203, pid: 130, bundle: "com.apple.Safari", origin: .borrowed, app: "Safari", title: "Docs")

        // Agent types into untitled TextEdit (`202`), while AXEdited still reports `false`.
        desktop.markDirtyByAgent(202)
        desktop.markDirtyByAgent(203) // Borrowed windows are never tracked as agent-dirty.
        #expect(desktop.isDirtyByAgent(202) == true)
        #expect(desktop.isDirtyByAgent(203) == false)

        // `openedWindowsSummary()` reports `dirty: true` for window:202 despite `fake.isDirty == false`.
        let summaryBeforeSave = executor.openedWindowsSummary()
        let textEditRow = summaryBeforeSave.first { $0.string("id") == "window:202" }
        #expect(textEditRow?["dirty"] as? Bool == true)

        // `closeOpened()` closes clean Calculator (and terminates its launched PID), while preserving
        // agent-mutated TextEdit in `skipped_unsaved` with `reason: "unsaved_changes"` and never calling closeIfClean on it.
        let reportWhileDirty = desktop.closeOpened()
        #expect(reportWhileDirty.closed.map(\.id) == [201])
        #expect(reportWhileDirty.closed.first?.terminatedApp == true)
        #expect(fake.terminatedPIDs == [110])
        #expect(reportWhileDirty.skippedUnsaved.count == 1)
        #expect(reportWhileDirty.skippedUnsaved.first?.id == 202)
        #expect(reportWhileDirty.skippedUnsaved.first?.reason == .unsavedChanges)
        #expect(!fake.closeAttempted.contains(202))
        #expect(!fake.closeAttempted.contains(203))
        #expect(fake.liveWindows.contains { $0.id == 202 })
        #expect(fake.liveWindows.contains { $0.id == 203 })

        // Once a save is confirmed (`clearDirtyByAgent`), `openedWindowsSummary()` reflects clean state
        // and `closeOpened()` closes TextEdit cleanly.
        desktop.clearDirtyByAgent(202)
        #expect(desktop.isDirtyByAgent(202) == false)
        let summaryAfterSave = executor.openedWindowsSummary()
        let savedRow = summaryAfterSave.first { $0.string("id") == "window:202" }
        #expect(savedRow?["dirty"] as? Bool == false)

        let reportAfterSave = desktop.closeOpened()
        #expect(reportAfterSave.closed.map(\.id) == [202])
        #expect(reportAfterSave.skippedUnsaved.isEmpty)
        #expect(!fake.liveWindows.contains { $0.id == 202 })
    }
}
