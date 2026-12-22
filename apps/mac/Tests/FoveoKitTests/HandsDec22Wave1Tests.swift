import AppKit
import CoreGraphics
import Testing
@testable import FoveoKit

/// Silent, deterministic regression tests for Wave 1 of the Dec 22 Mac user-test fixes:
/// - #1: Non-trapping `secure_input` handback, IOKit owner parsing, truthful HUD text, and escape via `open <otherApp>` / `hands_end_session`
/// - #6: Windowless app-bound `menu` and window-creation chords (`Meta+n`/`Meta+t`/`Meta+o`)
/// - #8: Browser toolbar full-selection replacement allowed for `type` while keeping document/web selection guard intact
/// - #9: Stale closed window reconciliation on `targets()`, `.optionAll` ghost pruning, and `opened_windows` tracking
/// - #10a: Post-switch Z-order settle before occlusion failure
/// - #10c: Pre-click hit verification + Y-mirror correction for upside-down 3D views (Apple Chess)
/// - #10d: Chooser confirmation button (`Create`) intentional close classification
/// - #10e: Single-window `desktopIndependentWindow` uncropped off-screen capture + password redaction + off-display pointer guard
/// - #10f: `open` candidate classification keeps document windows with attached sheets bindable instead of throwing `dialog`
/// - #10g: Apple Numbers custom canvas 1-line cell hint
/// - #10h: Compact blocker-first failure context cap (`<= 10 lines / <= 600 chars`) and noiseless `reasonText`
private final class Wave1SecureTestState: @unchecked Sendable {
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

private final class Wave1FakeDesktop: HandsDesktopSystem {
    var live = [HandsDesktopWindow]()
    var screens = [HandsDesktopDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))]
    func windows() -> [HandsDesktopWindow] { live }
    func displays() -> [HandsDesktopDisplay] { screens }
    func busy(_ window: HandsAgentWindow) -> Bool { false }
    func hide(pid: pid_t) -> Bool { true }
    func unhide(pid: pid_t) -> Bool { true }
    func minimize(_ window: inout HandsAgentWindow) -> Bool { true }
    func restore(_ window: HandsAgentWindow) -> Bool { true }
}

@MainActor
@Suite
struct HandsDec22Wave1Tests {
    init() { Outside.makeInert() }

    private typealias SecureTestState = Wave1SecureTestState
    private typealias FakeDesktop = Wave1FakeDesktop

    // MARK: 1. Secure input non-trapping handback & honest owner (#1)

    @Test func testSecureInputDoesNotTrapOtherAppsOrMisreportPausedByUser() async throws {
        // Public IOKit IOConsoleUsers parser picks the active console user's secure-input PID.
        let consoleUsers: [[String: Any]] = [
            ["kCGSessionOnConsoleKey": false, "kCGSSessionSecureInputPID": 111],
            ["kCGSessionOnConsoleKey": true, "kCGSSessionSecureInputPID": 4242],
        ]
        #expect(HandsGuard.parseSecureInputPID(from: consoleUsers) == 4242)
        #expect(HandsGuard.parseSecureInputPID(from: [["kCGSessionOnConsoleKey": true, "kCGSSessionSecureInputPID": 0]]) == nil)
        #expect(HandsGuard.parseSecureInputPID(from: []) == nil)

        // Verified vs inferred owner wording stays honest.
        let inferredOwner = HandsGuard.SecureInputOwner(pid: 501, app: "Safari", bundle: "com.apple.Safari", inferredFromFrontmost: true)
        let inferredDetail = HandsGuard.secureInputDetail(owner: inferredOwner)
        #expect(inferredDetail.contains("frontmost app: Safari") && inferredDetail.contains("another app may be holding"))

        // Session machine shows truthful secure-input title & detail instead of "Paused · you have control".
        var machine = HandsSessionMachine()
        machine.apply(.touch(agent: "claude-code"), now: 0)
        machine.apply(.secureInputHandback(app: "Safari", text: ""), now: 1)
        #expect(machine.state == .paused)
        #expect(machine.snapshot.handback == true)
        #expect(machine.snapshot.pausedByYou == false)
        #expect(machine.snapshot.title == "Password box active in Safari")
        #expect(machine.snapshot.detail?.contains("Safari") == true)

        // Executor in `.secureInput` state:
        // (a) plan targeting Safari (same app) or non-escape plan returns `reason: "secure_input"` (NEVER `paused_by_user`),
        // (b) `open Calculator` (different app) escapes cleanly once Secure Event Input clears,
        // (c) `hands_end_session` succeeds cleanly (never blocked by `.secureInput`).
        let executor = HandsMacExecutor(liveInput: false, desktop: FakeDesktop())
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        let safariOwner = HandsGuard.SecureInputOwner(pid: 501, app: "Safari", bundle: "com.apple.Safari", inferredFromFrontmost: false)
        let testState = SecureTestState()
        executor.secureInputProvider = {
            let active = testState.secureOn
            return (active, active ? safariOwner : nil)
        }
        executor.handbackState = .secureInput(pid: 501, app: "Safari", bundle: "com.apple.Safari")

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
                    // Simulates macOS clearing Safari's Secure Event Input as soon as Calculator activates.
                    testState.secureOn = false
                }
                return .success([99999])
            },
            url: { _ in .failure(.init(code: "live_input_off")) },
            reopen: { _ in .failure(.init(code: "live_input_off")) },
            running: { _ in true }
        )

        // Plan targeting Safari while secure input is active must report `secure_input`, NOT `paused_by_user`.
        executor.receive([
            "id": "p-same",
            "kind": "run",
            "plan_id": "plan-same",
            "approval": "builtin",
            "plan": ["target": "mac", "intent": "Open Safari", "finish": "none",
                     "steps": [["do": "open", "app": "Safari"]]] as JSONObject,
        ])
        let sameReply = try await sink.next()
        #expect(sameReply.string("status") == "stopped", "\(sameReply)")
        #expect(sameReply.string("reason") == "secure_input", "\(sameReply)")
        #expect(sameReply.string("reason") != "paused_by_user")
        #expect(sameReply.string("context").contains("Safari"), "\(sameReply)")
        #expect(testState.openedApps.isEmpty)

        // Status helper exposes active secure_input owner honestly.
        let secureSummary = try #require(executor.secureInputStatusSummary())
        #expect(secureSummary["active"] as? Bool == true)
        #expect(secureSummary.string("app") == "Safari")
        #expect(secureSummary["pid"] as? Int == 501)

        // `hands_end_session` is NOT trapped while in `.secureInput`.
        let ended = executor.endSession(by: .agent)
        #expect(ended != nil && ended?.string("state") == "ended")

        // Re-enter `.secureInput` and verify `open Calculator` escapes cleanly and clears handbackState.
        testState.secureOn = true
        executor.handbackState = .secureInput(pid: 501, app: "Safari", bundle: "com.apple.Safari")
        executor.receive([
            "id": "p-escape",
            "kind": "run",
            "plan_id": "plan-escape",
            "approval": "builtin",
            "plan": ["target": "mac", "intent": "Switch to Calculator", "finish": "none",
                     "steps": [["do": "open", "app": "Calculator"]]] as JSONObject,
        ])
        let escapeReply = try await sink.next()
        #expect(testState.openedApps == ["com.apple.calculator"])
        #expect(escapeReply.string("reason") != "paused_by_user" && escapeReply.string("reason") != "secure_input", "\(escapeReply)")
        #expect(executor.handbackState == .none)

        // Explicit `.secureField` handback still blocks agent endSession and holds plans with `paused_by_user`.
        executor.handbackState = .secureField(windowID: 77, app: "Safari")
        #expect(executor.endSession(by: .agent) == nil)
        executor.receive([
            "id": "p-field",
            "kind": "run",
            "plan_id": "plan-field",
            "approval": "builtin",
            "plan": ["target": "mac", "intent": "Open Calculator", "finish": "none",
                     "steps": [["do": "open", "app": "Calculator"]]] as JSONObject,
        ])
        let fieldReply = try await sink.next()
        #expect(fieldReply.string("status") == "stopped_by_user" && fieldReply.string("reason") == "paused_by_user")
    }

    // MARK: 2. Apple Chess 3D Y-flip pre-click hit verification & correction (#10c)

    @Test func testChessYFlipHitVerificationAndCorrection() {
        let board = CGRect(x: 100, y: 100, width: 400, height: 400)
        // Chess reports "white pawn, e2" at inverted Y (175, where black pawn e7 sits),
        // while true hit-test returns "white pawn, e2" at mirrored Y = 100 + (500 - 175) = 425.
        let reportedE2 = CGPoint(x: 300, y: 175)
        let expectedMirrored = CGPoint(x: 300, y: 425)
        #expect(HandsMacExecutor.mirrorY(reportedE2, in: board) == expectedMirrored)

        let corrected = HandsMacExecutor.verifyOrMirrorPoint(reportedE2, containerFrame: board) { pt in
            if abs(pt.y - 425) < 1 { return (true, "the button \"white pawn, e2\"") }
            return (false, "the button \"black pawn, e7\"")
        }
        #expect(corrected == .matched(expectedMirrored, mirrored: true))

        // Direct hit succeeds immediately without mirroring.
        let direct = HandsMacExecutor.verifyOrMirrorPoint(expectedMirrored, containerFrame: board) { pt in
            (abs(pt.y - 425) < 1, "the button \"white pawn, e2\"")
        }
        #expect(direct == .matched(expectedMirrored, mirrored: false))

        // Fail-closed invariant: if neither reported point nor Y-mirror hits the target, refuse cleanly.
        let failed = HandsMacExecutor.verifyOrMirrorPoint(reportedE2, containerFrame: board) { _ in
            (false, "the button \"black pawn, e7\"")
        }
        #expect(failed == .mismatch(foundDescription: "the button \"black pawn, e7\""))
    }

    // MARK: 3. Uncropped off-screen single-window capture, redaction & pointer guard (#10e)

    @Test func testDesktopIndependentWindowShotUncroppedOffScreen() throws {
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        // 60% off the right edge of the display: multi-window display capture would fail `mostlyOffDisplay`,
        // while single-window capture selects `desktopIndependentWindow` with full uncropped bounds.
        let offScreenWindow = CGRect(x: 1040, y: 100, width: 1000, height: 600)
        let singleMode = try HandsShot.captureMode(windowCount: 1, windowFrame: offScreenWindow, display: display).get()
        #expect(singleMode == .desktopIndependentWindow(captured: offScreenWindow))

        let multiResult = HandsShot.captureMode(windowCount: 2, windowFrame: offScreenWindow, display: display)
        if case .failure(let err) = multiResult {
            #expect(err == .mostlyOffDisplay)
        } else {
            Issue.record("Expected multi-window 60% off-screen capture to fail mostlyOffDisplay")
        }

        // Full uncropped window maps visible_rect to (0, 0, w, h) with clipped: false.
        let map = HandsShot.ImageMap(
            generation: 4,
            visible: CGRect(origin: .zero, size: offScreenWindow.size),
            pixels: CGSize(width: 1568, height: 941),
            clipped: false
        )
        #expect(!map.clipped)
        #expect(map.visible == CGRect(x: 0, y: 0, width: 1000, height: 600))
        let farRight = try #require(map.point(1568, 470.5))
        #expect(abs(farRight.x - 1000) < 0.5 && abs(farRight.y - 300) < 0.5)

        // Password redaction masks remain blacked out across the full uncropped window.
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil, width: 100, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 60))
        let rawImage = try #require(ctx.makeImage())
        let maskRect = HandsShot.pixels(
            CGRect(x: 1040 + 700, y: 100 + 200, width: 100, height: 60),
            area: offScreenWindow,
            scale: CGSize(width: 0.1, height: 0.1),
            height: 60
        )
        let redacted = try #require(HandsShot.masked(rawImage, masks: [maskRect]))
        var sample = [UInt8](repeating: 255, count: 4)
        let probeCtx = try #require(CGContext(
            data: &sample, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        // Sample inside masked region (x=75, y=23 in top-left -> y=37 in bottom-left CG coordinates).
        let crop = try #require(redacted.image.cropping(to: CGRect(x: 74, y: 22, width: 1, height: 1)))
        probeCtx.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(sample[0] == 0 && sample[1] == 0 && sample[2] == 0)

        // Off-display pointer coordinates are still rejected cleanly.
        #expect(!HandsMacExecutor.onDisplay(CGPoint(x: 999_999, y: 999_999)))
    }

    // MARK: 4. Browser toolbar full-selection replacement guard (#8)

    @Test func testBrowserToolbarFullSelectionAllowedForType() {
        let url = "https://en.wikipedia.org/wiki/Swift"
        let fullRange = CFRange(location: 0, length: url.utf16.count)
        let partialRange = CFRange(location: 8, length: 12)

        // Verified native browser toolbar address bar with full selection: allowed for `type`.
        #expect(HandsMacExecutor.allowsBrowserToolbarFullSelection(
            verb: "type", isBrowserToolbar: true, selectedRange: fullRange,
            valueLengthUTF16: url.utf16.count, selectedText: url
        ))

        // Partial selection in address bar: still refused.
        #expect(!HandsMacExecutor.allowsBrowserToolbarFullSelection(
            verb: "type", isBrowserToolbar: true, selectedRange: partialRange,
            valueLengthUTF16: url.utf16.count, selectedText: "en.wikipedia"
        ))

        // Document AXTextArea or web page input (not a native browser toolbar): still refused even on full selection!
        #expect(!HandsMacExecutor.allowsBrowserToolbarFullSelection(
            verb: "type", isBrowserToolbar: false, selectedRange: fullRange,
            valueLengthUTF16: url.utf16.count, selectedText: url
        ))

        // Non-`type` verbs (e.g. `key`) are not exempted by the toolbar rule.
        #expect(!HandsMacExecutor.allowsBrowserToolbarFullSelection(
            verb: "key", isBrowserToolbar: true, selectedRange: fullRange,
            valueLengthUTF16: url.utf16.count, selectedText: url
        ))
    }

    // MARK: 5. `open` with attached sheet binds cleanly instead of throwing `dialog` (#10f)

    @Test func testOpenWithSheetDoesNotThrowDialog() {
        let docWithSheet = HandsWindows.Info(id: 201, pid: 700, app: "Numbers", title: "Budget.numbers", bounds: CGRect(x: 0, y: 0, width: 900, height: 600), onScreen: true)
        let plainDoc = HandsWindows.Info(id: 202, pid: 700, app: "Numbers", title: "Notes.numbers", bounds: CGRect(x: 20, y: 20, width: 900, height: 600), onScreen: true)

        let sheetKind = HandsMacExecutor.classifyOpenCandidate(
            isModalAttr: false, subrole: "AXStandardWindow", hasSheets: true,
            isBrowser: false, hasTabs: false, hasPage: false
        )
        #expect(sheetKind == .documentWithSheet)

        // Lone window with an open Save sheet is returned as a valid candidate (never rejected as `.modal`).
        let loneRanked = HandsMacExecutor.rankOpenCandidates([(docWithSheet, sheetKind)])
        #expect(loneRanked.map(\.id) == [201])

        // True modal / system dialog windows remain `.modal` (distinct from document-with-sheet).
        let modalKind = HandsMacExecutor.classifyOpenCandidate(
            isModalAttr: true, subrole: "AXDialog", hasSheets: false,
            isBrowser: false, hasTabs: false, hasPage: false
        )
        #expect(modalKind == .modal)

        // When both a plain document and a document with a sheet exist, plain document ranks first and sheet doc remains eligible.
        let bothRanked = HandsMacExecutor.rankOpenCandidates([(docWithSheet, .documentWithSheet), (plainDoc, .document)])
        #expect(bothRanked.map(\.id) == [202, 201])
    }

    // MARK: 6. Compact blocker-first failure context cap (#10h)

    @Test func testCompactFailureContextCapsUnrelatedButtons() {
        let fortyToolbarButtons = (1...40).map { "  button \"Toolbar Action \($0) Long Description\" [g2:e\($0)]" }
        let formatted = HandsMacExecutor.formatCompactContext(
            header: "window 'Budget' (Numbers); active: Numbers, focus: textbox 'Save As' [g2:e99]",
            lines: fortyToolbarButtons
        )
        let lines = formatted.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count <= 10, "Expected <= 10 lines, got \(lines.count)")
        #expect(formatted.count <= 600, "Expected <= 600 chars, got \(formatted.count)")
        #expect(lines.first?.contains("Budget") == true)

        // Noisy "Fresh refs:" suffix removed on selection/occlusion/secure_input blockers.
        for reason in ["would_replace_selection", "occluded", "secure_input"] {
            let text = HandsMacExecutor.reasonText[reason] ?? ""
            #expect(!text.hasSuffix("Fresh refs:"), "Unexpected Fresh refs suffix on \(reason): \(text)")
        }
    }

    // MARK: 7. Stale closed window pruning & `opened_windows` tracking (#9)

    @Test func testStaleWindowReconcilePrunesClosedWindows() {
        let fake = FakeDesktop()
        fake.live = [
            HandsDesktopWindow(id: 100, pid: 500, bounds: CGRect(x: 100, y: 100, width: 600, height: 400), onScreen: true),
            HandsDesktopWindow(id: 101, pid: 500, bounds: CGRect(x: 200, y: 120, width: 600, height: 400), onScreen: true),
            HandsDesktopWindow(id: 102, pid: 501, bounds: CGRect(x: 300, y: 140, width: 600, height: 400), onScreen: true),
        ]
        let executor = HandsMacExecutor(liveInput: false, desktop: fake)
        executor.desktop.register(100, pid: 500, bundle: "com.apple.TextEdit", origin: .opened, app: "TextEdit", title: "Draft.txt")
        executor.desktop.register(101, pid: 500, bundle: "com.apple.TextEdit", origin: .opened, app: "TextEdit", title: "Closed.txt")
        executor.desktop.register(102, pid: 501, bundle: "com.apple.Notes", origin: .borrowed, app: "Notes", title: "Personal")
        #expect(executor.desktop.openedWindows.count == 2)

        // Window 101 closes outside Foveo. Calling `targets()` reconciles `HandsDesktop` immediately.
        fake.live.removeAll { $0.id == 101 }
        _ = executor.targets()
        #expect(executor.desktop.window(101) == nil)
        #expect(executor.desktop.window(100) != nil)
        #expect(executor.desktop.window(102) != nil)

        // `openedWindowsSummary()` tracks only live `.opened`/`.launched` windows (never `.borrowed`).
        let summary = executor.openedWindowsSummary()
        #expect(summary.count == 1)
        #expect(summary.first?.string("id") == "window:100")
        #expect(summary.first?.string("app") == "TextEdit")
        #expect(summary.first?.string("title") == "Draft.txt")
        #expect(summary.first?.string("origin") == "opened")

        // `.optionAll` ghost pruning predicate: rejects zero-memory & unconfirmed ghosts, keeps live off-Space windows.
        #expect(!HandsWindows.keepOffScreenWindow(
            title: "Choose a Template", memoryUsage: 0, sharingState: 1,
            axResponded: true, inAXWindows: false, windowMenuTitles: [], inShareableContent: false
        ))
        #expect(!HandsWindows.keepOffScreenWindow(
            title: "Closed Doc", memoryUsage: 4096, sharingState: Int(CGWindowSharingType.none.rawValue),
            axResponded: true, inAXWindows: false, windowMenuTitles: [], inShareableContent: nil
        ))
        #expect(!HandsWindows.keepOffScreenWindow(
            title: "Ghost", memoryUsage: 4096, sharingState: 1,
            axResponded: true, inAXWindows: false, windowMenuTitles: ["real doc"], inShareableContent: false
        ))
        #expect(HandsWindows.keepOffScreenWindow(
            title: "Real Doc", memoryUsage: 4096, sharingState: 1,
            axResponded: true, inAXWindows: false, windowMenuTitles: ["real doc"], inShareableContent: false
        ))
        #expect(HandsWindows.keepOffScreenWindow(
            title: "Minimized Doc", memoryUsage: 4096, sharingState: 1,
            axResponded: true, inAXWindows: true, windowMenuTitles: nil, inShareableContent: false
        ))
    }

    // MARK: 8. Windowless app steps (#6), Z-order settle (#10a), chooser close (#10d), Numbers hint (#10g)

    @Test func testWindowlessStepsZOrderSettleChooserCloseAndNumbersHint() {
        // #6: Windowless app permits `menu` and window-creation chords when boundApp is set, while still blocking ordinary edits.
        #expect(HandsMacExecutor.allowsWindowlessStep(["do": "key", "key": "Meta+n"], hasBoundApp: true))
        #expect(HandsMacExecutor.allowsWindowlessStep(["do": "key", "key": "Meta+t"], hasBoundApp: true))
        #expect(HandsMacExecutor.allowsWindowlessStep(["do": "key", "key": "Meta+o"], hasBoundApp: true))
        #expect(HandsMacExecutor.allowsWindowlessStep(["do": "menu", "path": ["File", "New Window"]], hasBoundApp: true))
        #expect(!HandsMacExecutor.allowsWindowlessStep(["do": "key", "key": "Meta+n"], hasBoundApp: false))
        #expect(!HandsMacExecutor.allowsWindowlessStep(["do": "type", "text": "hello"], hasBoundApp: true))
        #expect(!HandsMacExecutor.allowsWindowlessStep(["do": "press", "target": ["name": "Save"]], hasBoundApp: true))

        // #10a: Post-switch Z-order settle polls until frontmost + clear, returns immediately on clear or security.
        var polls = 0
        let settled = HandsMacExecutor.settleZOrder(
            timeout: 0.4,
            pollInterval: 0.01,
            running: { true },
            isFrontmost: { polls >= 2 },
            checkCover: {
                polls += 1
                if polls < 3 {
                    return .covered(HandsWindows.Blocker(id: 9, pid: 88, app: "Finder", title: "Old", bounds: .zero))
                }
                return .clear
            },
            sleep: { _ in }
        )
        #expect(settled == .clear && polls == 3)

        var secPolls = 0
        let secResult = HandsMacExecutor.settleZOrder(
            timeout: 0.4,
            pollInterval: 0.01,
            running: { true },
            isFrontmost: { true },
            checkCover: { secPolls += 1; return .security },
            sleep: { _ in }
        )
        #expect(secResult == .security && secPolls == 1)

        // #10d: Chooser confirmation buttons recognized as intentional closes.
        let createBtn = HandsNode(
            element: AXUIElementCreateApplication(1), axRole: "AXButton", subrole: "", role: "button",
            name: "Create", value: nil, enabled: true, focused: false, frame: nil, identifier: "", children: [], titleElement: nil
        )
        let otherBtn = HandsNode(
            element: AXUIElementCreateApplication(1), axRole: "AXButton", subrole: "", role: "button",
            name: "Bold", value: nil, enabled: true, focused: false, frame: nil, identifier: "", children: [], titleElement: nil
        )
        #expect(HandsMacExecutor.isChooserConfirmation(["do": "press"], node: createBtn, windowSubrole: "AXDialog", isDefaultButton: true))
        #expect(HandsMacExecutor.isChooserConfirmation(["do": "press"], node: otherBtn, windowSubrole: "AXDialog", isDefaultButton: true))
        #expect(!HandsMacExecutor.isChooserConfirmation(["do": "press"], node: otherBtn, windowSubrole: "AXStandardWindow", isDefaultButton: true))

        // #10g: Apple Numbers custom canvas hint appended only when no AXCell/AXTable rows are exposed.
        #expect(HandsMacExecutor.shouldAppendNumbersCanvasHint(bundle: "com.apple.iWork.Numbers", scoped: false, hasFind: false, sawTableOrCell: false))
        #expect(!HandsMacExecutor.shouldAppendNumbersCanvasHint(bundle: "com.apple.iWork.Numbers", scoped: false, hasFind: false, sawTableOrCell: true))
        #expect(!HandsMacExecutor.shouldAppendNumbersCanvasHint(bundle: "com.apple.iWork.Numbers", scoped: true, hasFind: false, sawTableOrCell: false))
        #expect(!HandsMacExecutor.shouldAppendNumbersCanvasHint(bundle: "com.apple.TextEdit", scoped: false, hasFind: false, sawTableOrCell: false))
    }
}
