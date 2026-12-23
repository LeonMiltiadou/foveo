import AppKit
import ApplicationServices
import CoreGraphics
import Testing
@testable import FoveoKit

/// Wave 3 regression suite for Dec 22 macOS user-test fixes:
/// - Expanded `background_only` (`ax_action`) for native buttons, radios, toggles & menus + `ForegroundWitness` (`#5`)
/// - Deterministic per-plan focus restoration to Terminal / IDE / Foveo / Electron windows (`#5`)
/// - 3-tier outcome schema parity (`ok: true` for `done`/`previewed`/`unconfirmed`, `ok: false` for real stops/errors) (`#4`)
/// - Safe `tidy: "close_opened"` skipping unsaved/sheet-open windows & never touching `.borrowed` windows (`#9`)
/// - Save sheet, Finder rename commit, browser navigation/title, and masked luma pixel-diff confirmation (`#4`)
/// - Wave 1 & Wave 2 cross-file hookups (`HandsWindows.companions`, `Blocker.describe`, `offSpaceWindowDetail`, status summaries) (`#1`, `#2`, `#3`, `#9`, `#10b`)
@MainActor
struct HandsDec22Wave3Tests {
    init() { Outside.makeInert() }

    private func solidImage(width: Int = 64, height: Int = 64, gray: UInt8, patchGray: UInt8? = nil, patchPixels: Int = 0) -> CGImage {
        var bytes = [UInt8](repeating: gray, count: width * height)
        if let patchGray {
            for i in 0..<min(patchPixels, bytes.count) {
                bytes[i] = patchGray
            }
        }
        let data = Data(bytes) as CFData
        let provider = CGDataProvider(data: data)!
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
    }

    private func row(
        _ id: Int,
        pid: Int,
        app: String,
        title: String = "",
        layer: Int = 0,
        alpha: Double = 1.0,
        bounds: CGRect = CGRect(x: 100, y: 100, width: 800, height: 600)
    ) -> [String: Any] {
        [
            kCGWindowNumber as String: id,
            kCGWindowOwnerPID as String: pid,
            kCGWindowOwnerName as String: app,
            kCGWindowName as String: title,
            kCGWindowLayer as String: layer,
            kCGWindowAlpha as String: alpha,
            kCGWindowBounds as String: bounds.dictionaryRepresentation,
        ]
    }

    // MARK: 1. Expanded background_only (`ax_action`) + ForegroundWitness (#5)

    @Test func testBackgroundOnlyAllowsNativeButtonAndMenuWithForegroundWitness() {
        // Native Calculator digit button, Numbers checkbox/radio/popup all route via ax_action.
        #expect(HandsMacExecutor.allowsBackgroundPressControl(
            axRole: "AXButton", subrole: "", name: "7", said: "",
            bundle: "com.apple.calculator", isChromium: false, inWebArea: false, secure: false, hasPressAction: true
        ))
        #expect(HandsMacExecutor.allowsBackgroundPressControl(
            axRole: "AXRadioButton", subrole: "", name: "Legend", said: "",
            bundle: "com.apple.iWork.Numbers", isChromium: false, inWebArea: false, secure: false, hasPressAction: true
        ))
        #expect(HandsMacExecutor.allowsBackgroundPressControl(
            axRole: "AXCheckBox", subrole: "", name: "Title", said: "",
            bundle: "com.apple.iWork.Numbers", isChromium: false, inWebArea: false, secure: false, hasPressAction: true
        ))
        #expect(HandsMacExecutor.allowsBackgroundPressControl(
            axRole: "AXPopUpButton", subrole: "", name: "Chart Style", said: "",
            bundle: "com.apple.iWork.Numbers", isChromium: false, inWebArea: false, secure: false, hasPressAction: true
        ))

        // Hard exclusions: browsers, Chromium, Finder, web areas, secure controls, window chrome, submit words, ellipsis dialogs.
        #expect(!HandsMacExecutor.allowsBackgroundPressControl(
            axRole: "AXButton", subrole: "", name: "Reload", said: "",
            bundle: "com.apple.Safari", isChromium: false, inWebArea: false, secure: false, hasPressAction: true
        ))
        #expect(!HandsMacExecutor.allowsBackgroundPressControl(
            axRole: "AXButton", subrole: "", name: "Click", said: "",
            bundle: "com.example.App", isChromium: true, inWebArea: false, secure: false, hasPressAction: true
        ))
        #expect(!HandsMacExecutor.allowsBackgroundPressControl(
            axRole: "AXButton", subrole: "", name: "Back", said: "",
            bundle: "com.apple.finder", isChromium: false, inWebArea: false, secure: false, hasPressAction: true
        ))
        #expect(!HandsMacExecutor.allowsBackgroundPressControl(
            axRole: "AXButton", subrole: "", name: "7", said: "",
            bundle: "com.apple.calculator", isChromium: false, inWebArea: true, secure: false, hasPressAction: true
        ))
        #expect(!HandsMacExecutor.allowsBackgroundPressControl(
            axRole: "AXButton", subrole: "AXCloseButton", name: "Close", said: "",
            bundle: "com.apple.calculator", isChromium: false, inWebArea: false, secure: false, hasPressAction: true
        ))
        #expect(!HandsMacExecutor.allowsBackgroundPressControl(
            axRole: "AXButton", subrole: "", name: "Delete", said: "",
            bundle: "com.apple.Notes", isChromium: false, inWebArea: false, secure: false, hasPressAction: true
        ))
        #expect(!HandsMacExecutor.allowsBackgroundPressControl(
            axRole: "AXButton", subrole: "", name: "Export…", said: "",
            bundle: "com.apple.Preview", isChromium: false, inWebArea: false, secure: false, hasPressAction: true
        ))

        // Native menus: benign AppKit menu items allowed; browsers, Finder, risky menus, and modal ellipsis menus refused.
        #expect(HandsMacExecutor.allowsBackgroundMenu(
            path: ["Format", "Wrap to Page"], bundle: "com.apple.TextEdit", isChromium: false, hasPressAction: true
        ))
        #expect(!HandsMacExecutor.allowsBackgroundMenu(
            path: ["File", "Quit"], bundle: "com.apple.TextEdit", isChromium: false, hasPressAction: true
        ))
        #expect(!HandsMacExecutor.allowsBackgroundMenu(
            path: ["File", "Export…"], bundle: "com.apple.Preview", isChromium: false, hasPressAction: true
        ))
        #expect(!HandsMacExecutor.allowsBackgroundMenu(
            path: ["View", "Reload Page"], bundle: "com.apple.Safari", isChromium: false, hasPressAction: true
        ))
        #expect(!HandsMacExecutor.allowsBackgroundMenu(
            path: ["File", "New Finder Window"], bundle: "com.apple.finder", isChromium: false, hasPressAction: true
        ))

        // Foreground witness stays intact when Terminal/Foveo/Electron stays frontmost; aborts if target raises itself.
        let witness = HandsMacExecutor.ForegroundWitness(pid: 7001, app: "Terminal", windowID: 550)
        #expect(HandsMacExecutor.witnessIntact(witness: witness, frontmostPID: 7001, boundPID: 8002, allowSamePID: false))
        #expect(!HandsMacExecutor.witnessIntact(witness: witness, frontmostPID: 8002, boundPID: 8002, allowSamePID: false))
        #expect(!HandsMacExecutor.witnessIntact(witness: witness, frontmostPID: 7001, boundPID: 7001, allowSamePID: false))
        #expect(HandsMacExecutor.witnessIntact(witness: witness, frontmostPID: 7001, boundPID: 7001, allowSamePID: true))
    }

    // MARK: 2. Deterministic per-plan focus restoration (#5)

    @Test func testPerPlanFocusRestorationReturnsToUserWindow() {
        // Restores user's Terminal, Foveo, or Electron IDE across plan #1, #2, #3 when plan stole focus.
        for (pid, bundle) in [(pid_t(1001), "com.apple.Terminal"), (pid_t(1002), "com.foveo.app"), (pid_t(1003), "com.todesktop.editor")] {
            #expect(HandsMacExecutor.shouldRestorePlanOrigin(
                stoleFocus: true, handback: false, isRunning: true,
                pausesUnchanged: true, inputUnchanged: true, recentInput: false,
                originPID: pid, originBundle: bundle, boundPID: 9999
            ))
        }
        // Refuses restoration on handback, user takeover/input, stop, same PID, or systemSecurity prompt.
        #expect(!HandsMacExecutor.shouldRestorePlanOrigin(
            stoleFocus: true, handback: true, isRunning: true,
            pausesUnchanged: true, inputUnchanged: true, recentInput: false,
            originPID: 1001, originBundle: "com.apple.Terminal", boundPID: 9999
        ))
        #expect(!HandsMacExecutor.shouldRestorePlanOrigin(
            stoleFocus: true, handback: false, isRunning: true,
            pausesUnchanged: false, inputUnchanged: true, recentInput: false,
            originPID: 1001, originBundle: "com.apple.Terminal", boundPID: 9999
        ))
        #expect(!HandsMacExecutor.shouldRestorePlanOrigin(
            stoleFocus: true, handback: false, isRunning: true,
            pausesUnchanged: true, inputUnchanged: true, recentInput: true,
            originPID: 1001, originBundle: "com.apple.Terminal", boundPID: 9999
        ))
        #expect(!HandsMacExecutor.shouldRestorePlanOrigin(
            stoleFocus: true, handback: false, isRunning: true,
            pausesUnchanged: true, inputUnchanged: true, recentInput: false,
            originPID: 500, originBundle: "com.apple.SecurityAgent", boundPID: 9999
        ))
        #expect(!HandsMacExecutor.shouldRestorePlanOrigin(
            stoleFocus: false, handback: false, isRunning: true,
            pausesUnchanged: true, inputUnchanged: true, recentInput: false,
            originPID: 1001, originBundle: "com.apple.Terminal", boundPID: 9999
        ))
        // Never chase a user who switched away to a third window during approval or execution.
        #expect(!HandsMacExecutor.shouldRestorePlanOrigin(
            stoleFocus: true, handback: false, isRunning: true,
            pausesUnchanged: true, inputUnchanged: true, recentInput: false,
            originPID: 1001, originBundle: "com.apple.Terminal", boundPID: 9999,
            permitted: true, workStillFront: false, focusChangedStop: false
        ))
        #expect(!HandsMacExecutor.shouldRestorePlanOrigin(
            stoleFocus: true, handback: false, isRunning: true,
            pausesUnchanged: true, inputUnchanged: true, recentInput: false,
            originPID: 1001, originBundle: "com.apple.Terminal", boundPID: 9999,
            permitted: true, workStillFront: true, focusChangedStop: true
        ))
    }

    // MARK: 3. Three-tier outcome schema parity (#4 Phase B + #9 + #3)

    @Test func testThreeTierOutcomeSchemaParity() throws {
        // Tier 1: done -> ok: true, verified: true, dispatched: true, needs_check: false.
        let doneFlags = HandsHub.outcomeFlags(status: "done", steps: [["i": 1, "status": "ok", "effect": "confirmed"]])
        #expect(doneFlags.ok == true && doneFlags.verified == true && doneFlags.dispatched == true && doneFlags.needsCheck == false)

        // Tier 2: unconfirmed -> ok: true, verified: false, dispatched: true, needs_check: true.
        let unconfirmedFlags = HandsHub.outcomeFlags(status: "unconfirmed", steps: [["i": 1, "status": "ok", "effect": "sent"]])
        #expect(unconfirmedFlags.ok == true && unconfirmedFlags.verified == false && unconfirmedFlags.dispatched == true && unconfirmedFlags.needsCheck == true)

        // Previewed -> ok: true, verified: false, dispatched: false, needs_check: false.
        let previewFlags = HandsHub.outcomeFlags(status: "previewed", steps: [["i": 1, "status": "not_run"]])
        #expect(previewFlags.ok == true && previewFlags.verified == false && previewFlags.dispatched == false && previewFlags.needsCheck == false)

        // Tier 3: real stops/denials/errors -> ok: false, verified: false.
        let deniedFlags = HandsHub.outcomeFlags(status: "denied", steps: [["i": 1, "status": "not_run"]])
        #expect(deniedFlags.ok == false && deniedFlags.verified == false && deniedFlags.dispatched == false && deniedFlags.needsCheck == false)

        let deniedAfterUncertain = HandsHub.outcomeFlags(status: "denied", steps: [
            ["i": 1, "status": "ok", "effect": "sent"],
            ["i": 2, "status": "not_run"],
        ])
        #expect(deniedAfterUncertain.ok == false && deniedAfterUncertain.verified == false && deniedAfterUncertain.dispatched == true && deniedAfterUncertain.needsCheck == true)

        let stoppedAfterSend = HandsHub.outcomeFlags(status: "stopped", steps: [["i": 1, "status": "unknown"]])
        #expect(stoppedAfterSend.ok == false && stoppedAfterSend.verified == false && stoppedAfterSend.dispatched == true && stoppedAfterSend.needsCheck == true)

        let stoppedBeforeDispatch = HandsHub.outcomeFlags(status: "stopped", steps: [["i": 1, "status": "failed", "reason": "not_found"]])
        #expect(stoppedBeforeDispatch.ok == false && stoppedBeforeDispatch.verified == false && stoppedBeforeDispatch.dispatched == true && stoppedBeforeDispatch.needsCheck == false)

        // Schema validation for all Wave 3 additive fields.
        _ = try HandsValidator.object("EndSessionInput", ["tidy": "close_opened"] as JSONObject)
        _ = try HandsValidator.object("OpenStep", ["do": "open", "app": "Finder", "new_window": true] as JSONObject)
        _ = try HandsValidator.object("ControlTarget", [
            "id": "window:42", "surface": "mac", "on_screen": false, "off_screen_reason": "other_space",
        ] as JSONObject)
        _ = try HandsValidator.object("SessionResult", [
            "state": "ended",
            "hidden": 0,
            "returned": true,
            "closed": [["id": "window:101", "app": "Calculator", "title": "Calculator", "origin": "launched", "terminated_app": true]],
            "skipped_unsaved": [["id": "window:102", "app": "TextEdit", "title": "Draft.txt", "reason": "unsaved_changes"]],
            "opened_windows": [["id": "window:102", "pid": 500, "bundle": "com.apple.TextEdit", "app": "TextEdit", "title": "Draft.txt", "origin": "opened", "dirty": true]],
            "secure_input": ["active": true, "app": "Safari", "pid": 310, "bundle": "com.apple.Safari"],
        ] as JSONObject)
        _ = try HandsValidator.object("StepResult", [
            "i": 1, "status": "ok", "effect": "confirmed", "evidence": "sheet_closed", "verification": "sheet_dismissed",
        ] as JSONObject)
        _ = try HandsValidator.object("StepResult", [
            "i": 1, "status": "ok", "effect": "confirmed", "evidence": "document_saved",
        ] as JSONObject)
        _ = try HandsValidator.object("StepResult", [
            "i": 1, "status": "ok", "effect": "confirmed", "evidence": "navigation_changed",
        ] as JSONObject)
    }

    // MARK: 4. Safe tidy: "close_opened" (#9)

    private final class FakeCloseDesktopSystem: HandsDesktopSystem {
        var liveWindows: [HandsDesktopWindow]
        var dirtyIDs: Set<CGWindowID>
        var sheetIDs: Set<CGWindowID>
        var closeAttempted: [CGWindowID] = []
        var terminatedPIDs: [pid_t] = []

        init(live: [HandsDesktopWindow], dirty: Set<CGWindowID> = [], sheets: Set<CGWindowID> = []) {
            self.liveWindows = live
            self.dirtyIDs = dirty
            self.sheetIDs = sheets
        }

        func windows() -> [HandsDesktopWindow] { liveWindows }
        func displays() -> [HandsDesktopDisplay] { [HandsDesktopDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))] }
        func busy(_ window: HandsAgentWindow) -> Bool { sheetIDs.contains(window.id) }
        func hide(pid: pid_t) -> Bool { false }
        func unhide(pid: pid_t) -> Bool { false }
        func minimize(_ window: inout HandsAgentWindow) -> Bool { false }
        func restore(_ window: HandsAgentWindow) -> Bool { false }
        func isDirty(_ window: HandsAgentWindow) -> Bool? { dirtyIDs.contains(window.id) }

        func closeIfClean(_ window: HandsAgentWindow) -> HandsCloseAttempt {
            closeAttempted.append(window.id)
            if let skip = HandsDesktop.closeSafetyDecision(
                edited: dirtyIDs.contains(window.id),
                editedBadge: false,
                sheetCount: sheetIDs.contains(window.id) ? 1 : 0,
                hasCloseButton: true
            ) {
                return .skipped(skip)
            }
            liveWindows.removeAll { $0.id == window.id }
            return .closed
        }

        func terminateIfNoWindows(pid: pid_t) -> Bool {
            guard liveWindows.filter({ $0.pid == pid }).isEmpty else { return false }
            terminatedPIDs.append(pid)
            return true
        }
    }

    @Test func testEndSessionCloseOpenedSkipsDirtyWindows() {
        // Pure safety-gate truth table (fail-closed when clean state cannot be established).
        #expect(HandsDesktop.closeSafetyDecision(edited: false, editedBadge: false, sheetCount: 0, hasCloseButton: true) == nil)
        #expect(HandsDesktop.closeSafetyDecision(edited: nil, editedBadge: false, sheetCount: 0, hasCloseButton: true, hasDocument: false, bundle: "com.apple.calculator") == nil)
        #expect(HandsDesktop.closeSafetyDecision(edited: nil, editedBadge: nil, sheetCount: 0, hasCloseButton: true, hasDocument: false, bundle: "com.apple.calculator") == .closeUnavailable)
        #expect(HandsDesktop.closeSafetyDecision(edited: nil, editedBadge: false, sheetCount: 0, hasCloseButton: true, hasDocument: true, bundle: "com.apple.TextEdit") == .closeUnavailable)
        #expect(HandsDesktop.closeSafetyDecision(edited: true, editedBadge: false, sheetCount: 0, hasCloseButton: true) == .unsavedChanges)
        #expect(HandsDesktop.closeSafetyDecision(edited: false, editedBadge: true, sheetCount: 0, hasCloseButton: true) == .unsavedChanges)
        #expect(HandsDesktop.closeSafetyDecision(edited: false, editedBadge: false, sheetCount: 1, hasCloseButton: true) == .sheetOpen)
        #expect(HandsDesktop.closeSafetyDecision(edited: false, editedBadge: false, sheetCount: 0, hasCloseButton: false) == .closeUnavailable)

        let fake = FakeCloseDesktopSystem(
            live: [
                HandsDesktopWindow(id: 101, pid: 10, bounds: CGRect(x: 0, y: 0, width: 240, height: 320), onScreen: true),
                HandsDesktopWindow(id: 102, pid: 20, bounds: CGRect(x: 300, y: 0, width: 600, height: 400), onScreen: true),
                HandsDesktopWindow(id: 103, pid: 30, bounds: CGRect(x: 400, y: 50, width: 700, height: 500), onScreen: true),
                HandsDesktopWindow(id: 104, pid: 40, bounds: CGRect(x: 500, y: 50, width: 900, height: 600), onScreen: true),
            ],
            dirty: [102],
            sheets: [103]
        )
        let desktop = HandsDesktop(system: fake)
        desktop.register(101, pid: 10, bundle: "com.apple.calculator", origin: .launched, app: "Calculator", title: "Calculator")
        desktop.register(102, pid: 20, bundle: "com.apple.TextEdit", origin: .opened, app: "TextEdit", title: "Draft.txt")
        desktop.register(103, pid: 30, bundle: "com.apple.iWork.Numbers", origin: .opened, app: "Numbers", title: "Budget")
        desktop.register(104, pid: 40, bundle: "com.apple.Safari", origin: .borrowed, app: "Safari", title: "Docs")

        let (hidden, report) = desktop.endWithReport(tidy: "close_opened")
        #expect(hidden == 0)
        #expect(report?.closed.count == 1)
        #expect(report?.closed.first?.id == 101)
        #expect(report?.closed.first?.terminatedApp == true)
        #expect(fake.terminatedPIDs == [10])

        #expect(report?.skippedUnsaved.count == 2)
        #expect(report?.skippedUnsaved.contains(where: { $0.id == 102 && $0.reason == .unsavedChanges }) == true)
        #expect(report?.skippedUnsaved.contains(where: { $0.id == 103 && $0.reason == .sheetOpen }) == true)

        // Borrowed Safari window (104) must NEVER be attempted or closed.
        #expect(!fake.closeAttempted.contains(104))
        #expect(fake.liveWindows.contains(where: { $0.id == 104 }))
        #expect(fake.liveWindows.contains(where: { $0.id == 102 }))
        #expect(fake.liveWindows.contains(where: { $0.id == 103 }))
        #expect(!fake.liveWindows.contains(where: { $0.id == 101 }))
    }

    // MARK: 5. Save sheet, Finder rename, navigation & masked luma pixel-diff confirmation (#4)

    @Test func testSaveAndFinderRenameAndPixelDiffConfirmation() {
        // Save sheet Save press confirmation.
        let dirtyBefore = HandsObserved.DocumentSaveState(edited: true, title: "Untitled", editedBadge: true, document: nil)
        let savedAfter = HandsObserved.DocumentSaveState(edited: false, title: "Budget.numbers", editedBadge: false, document: "file:///tmp/Budget.numbers")
        let saved = HandsObserved.saveSheetPressOutcome(
            isSaveButton: true, openedNestedAlert: false, sheetDismissed: true,
            saveBefore: dirtyBefore, saveAfter: savedAfter, docBefore: "", docAfter: "file:///tmp/Budget.numbers"
        )
        #expect(saved?.evidence == "document_saved" && saved?.verification == nil)

        let titleOnly = HandsObserved.saveSheetPressOutcome(
            isSaveButton: true, openedNestedAlert: false, sheetDismissed: true,
            saveBefore: HandsObserved.DocumentSaveState(edited: nil, title: "Untitled", editedBadge: nil, document: nil),
            saveAfter: HandsObserved.DocumentSaveState(edited: nil, title: "Notes.txt", editedBadge: nil, document: nil),
            docBefore: "", docAfter: ""
        )
        #expect(titleOnly?.evidence == "title_changed" && titleOnly?.verification == nil)

        let cleanDismiss = HandsObserved.saveSheetPressOutcome(
            isSaveButton: true, openedNestedAlert: false, sheetDismissed: true,
            saveBefore: nil, saveAfter: nil, docBefore: "", docAfter: ""
        )
        #expect(cleanDismiss?.evidence == "sheet_closed" && cleanDismiss?.verification == "sheet_dismissed")

        let replaceAlert = HandsObserved.saveSheetPressOutcome(
            isSaveButton: true, openedNestedAlert: true, sheetDismissed: false,
            saveBefore: dirtyBefore, saveAfter: nil, docBefore: "", docAfter: ""
        )
        #expect(replaceAlert?.evidence == "sheet_opened")

        let notDismissed = HandsObserved.saveSheetPressOutcome(
            isSaveButton: true, openedNestedAlert: false, sheetDismissed: false,
            saveBefore: dirtyBefore, saveAfter: nil, docBefore: "", docAfter: ""
        )
        #expect(notDismissed == nil)

        // Finder rename commit (Enter) confirmation.
        #expect(HandsMacExecutor.finderRenameCommitConfirmed(
            beforeName: "draft-v1.txt", editedText: "approved-final.txt", editorClosed: true, observedItemName: "approved-final.txt"
        ))
        #expect(!HandsMacExecutor.finderRenameCommitConfirmed(
            beforeName: "draft-v1.txt", editedText: "approved-final.txt", editorClosed: false, observedItemName: "approved-final.txt"
        ))
        #expect(!HandsMacExecutor.finderRenameCommitConfirmed(
            beforeName: "draft-v1.txt", editedText: "approved-final.txt", editorClosed: true, observedItemName: "draft-v1.txt"
        ))
        // Extension-only edit with unchanged observed item must not confirm.
        #expect(!HandsMacExecutor.finderRenameCommitConfirmed(
            beforeName: "report.txt", editedText: "report.txt.bak", editorClosed: true, observedItemName: "report.txt"
        ))

        // Browser/app press navigation & title confirmation (recovered read from nil/empty must not confirm).
        #expect(HandsObserved.navigationOrTitleEvidence(
            titleBefore: nil, titleAfter: "Home",
            addressBefore: nil, addressAfter: "https://example.test/a"
        ) == nil)
        #expect(HandsObserved.navigationOrTitleEvidence(
            titleBefore: "", titleAfter: "Home",
            addressBefore: "", addressAfter: "https://example.test/a"
        ) == nil)
        #expect(HandsObserved.navigationOrTitleEvidence(
            titleBefore: "Home", titleAfter: "Home",
            addressBefore: "https://example.test/a", addressAfter: "https://example.test/b"
        ) == "navigation_changed")
        #expect(HandsObserved.navigationOrTitleEvidence(
            titleBefore: "Home", titleAfter: "Search Results",
            addressBefore: "https://example.test/a", addressAfter: "https://example.test/a"
        ) == "title_changed")
        #expect(HandsObserved.navigationOrTitleEvidence(
            titleBefore: "Home", titleAfter: "Home",
            addressBefore: "https://example.test/a", addressAfter: "https://example.test/a"
        ) == nil)

        // Targeted pixel diff eligibility & luma diff threshold behavior.
        #expect(HandsObserved.usesTargetedPixelDiff(
            verb: "click_at", axRole: "AXGroup", role: "group", readable: true, inMenu: false, bundle: "com.apple.Safari"
        ))
        #expect(HandsObserved.usesTargetedPixelDiff(
            verb: "drag", axRole: "AXButton", role: "button", readable: true, inMenu: false, bundle: "com.apple.Chess"
        ))
        #expect(!HandsObserved.usesTargetedPixelDiff(
            verb: "drag", axRole: "AXSlider", role: "slider", readable: true, inMenu: false, bundle: "com.apple.Preview"
        ))

        let base = solidImage(gray: 200)
        let tinyNoise = solidImage(gray: 200, patchGray: 240, patchPixels: 3)
        let lowDelta = solidImage(gray: 200, patchGray: 208, patchPixels: 40)
        let realDraw = solidImage(gray: 200, patchGray: 120, patchPixels: 24)
        #expect(!HandsShot.lumaPixelsDiffer(base, base))
        #expect(!HandsShot.lumaPixelsDiffer(base, tinyNoise))
        #expect(!HandsShot.lumaPixelsDiffer(base, lowDelta))
        #expect(HandsShot.lumaPixelsDiffer(base, realDraw))
    }

    // MARK: 6. Owned companions, Blocker.describe, off-Space detail & status summaries (#1, #2, #3, #9, #10b)

    @Test func testOwnedCompanionsAndPalettesAndOpenNewWindowHookups() {
        let boundFrame = CGRect(x: 100, y: 80, width: 1000, height: 700)
        let popoverFrame = CGRect(x: 980, y: 120, width: 320, height: 400) // extends 200pt past main window edge
        let siblingFrame = CGRect(x: 200, y: 140, width: 800, height: 600)
        let rows = [
            row(335_288, pid: 42, app: "Numbers", title: "", bounds: popoverFrame),
            row(335_299, pid: 42, app: "Numbers", title: "Other Sheet", bounds: siblingFrame),
            row(335_280, pid: 42, app: "Numbers", title: "Budget", bounds: boundFrame),
        ]
        let subroles: [CGWindowID: String] = [
            335_280: "AXStandardWindow",
            335_288: "",
            335_299: "AXStandardWindow",
        ]
        // Wired `HandsWindows.companions` includes intersecting own popover when boundIsMain == true,
        // and strictly excludes sibling AXStandardWindow.
        let comps = HandsWindows.companions(of: 335_280, pid: 42, rows: rows, subroles: subroles, boundIsMain: true)
        #expect(comps.contains(335_288))
        #expect(!comps.contains(335_299))

        // Blocker.describe names same-PID blockers explicitly instead of generic text.
        let ownPopover = HandsWindows.Blocker(id: 335_288, pid: 42, app: "Numbers", title: "", bounds: popoverFrame)
        #expect(ownPopover.describe(over: boundFrame, boundPID: 42).contains("Own popover of Numbers"))
        let ownTitled = HandsWindows.Blocker(id: 335_299, pid: 42, app: "Numbers", title: "Other Sheet", bounds: siblingFrame)
        #expect(ownTitled.describe(over: boundFrame, boundPID: 42).contains("Another window of Numbers \"Other Sheet\""))

        // Off-Space open detail mentions `new_window: true`.
        let offSpace = [HandsWindows.Info(id: 901, pid: 55, app: "Finder", title: "Receipts", bounds: .zero, onScreen: false)]
        let detail = HandsMacExecutor.offSpaceWindowDetail(app: "Finder", windows: offSpace)
        #expect(detail.contains("new_window: true"))
        #expect(detail.contains("window:901"))

        // Wave 1 status summaries (`secure_input` and `opened_windows`) flow into `sessionResult()`.
        let fake = FakeCloseDesktopSystem(live: [
            HandsDesktopWindow(id: 501, pid: 88, bounds: CGRect(x: 0, y: 0, width: 300, height: 400), onScreen: true),
        ], dirty: [501])
        let executor = HandsMacExecutor(liveInput: false, desktop: fake)
        executor.desktop.register(501, pid: 88, bundle: "com.apple.TextEdit", origin: .opened, app: "TextEdit", title: "Notes.txt")
        executor.secureInputProvider = {
            (true, HandsGuard.SecureInputOwner(pid: 77, app: "Safari", bundle: "com.apple.Safari", inferredFromFrontmost: false))
        }
        let session = executor.sessionResult()
        let secure = session["secure_input"] as? JSONObject
        #expect(secure?["active"] as? Bool == true)
        #expect(secure?.string("app") == "Safari")
        #expect(secure?["pid"] as? Int == 77)
        let opened = session["opened_windows"] as? [JSONObject]
        #expect(opened?.count == 1)
        #expect(opened?.first?.string("id") == "window:501")
        #expect(opened?.first?["dirty"] as? Bool == true)
    }
}
