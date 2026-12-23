import AppKit
import Testing
@testable import FoveoKit

/// Regression tests for real-world macOS Hands reliability bugs found in blind multi-app trials:
/// attached sheets and child modal panels (e.g. Finder Go to Folder), NSOpenPanel column-view row
/// stability and list-view scrolling, honest Save/Menu/Calculator confirmation, and Terminal
/// scrollback typing + Cmd+K handling.
@MainActor
struct HandsGauntletRegressionTests {
    init() { Outside.makeInert() }

    private func row(_ id: Int, pid: Int, app: String, title: String = "", layer: Int = 0,
                     bounds: CGRect = CGRect(x: 100, y: 100, width: 600, height: 400)) -> [String: Any] {
        [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid, kCGWindowOwnerName as String: app,
         kCGWindowName as String: title, kCGWindowLayer as String: layer, kCGWindowAlpha as String: 1.0,
         kCGWindowBounds as String: bounds.dictionaryRepresentation]
    }

    private func node(_ pid: Int32, _ axRole: String, _ name: String, identifier: String = "", subrole: String = "") -> HandsNode {
        HandsNode(element: AXUIElementCreateApplication(pid), axRole: axRole, subrole: subrole,
                  role: HandsAX.role(axRole, subrole), name: name, value: nil, enabled: true, focused: false,
                  frame: CGRect(x: 0, y: 0, width: 120, height: 24), identifier: identifier, children: [], titleElement: nil)
    }

    // MARK: Attached sheets and child modal panels

    @Test func attachedSheetAndChildPanelOwnershipDistinguishesParentChildFromSiblingDocument() {
        // An explicit child sheet of the parent always belongs to the parent; a focused AXSheet
        // only attaches when this document window is main (never stealing a sibling document's sheet).
        #expect(HandsWindows.isAttachedChild(role: "AXWindow", subrole: "", modal: false, isSheetOfParent: true, parentIsMain: false))
        #expect(HandsWindows.isAttachedChild(role: "AXSheet", subrole: "", modal: false, isSheetOfParent: false, parentIsMain: true))
        #expect(!HandsWindows.isAttachedChild(role: "AXSheet", subrole: "", modal: false, isSheetOfParent: false, parentIsMain: false))
        // A modal or floating child panel (e.g. Finder Go to Folder) belongs to the parent while the parent is main.
        #expect(HandsWindows.isAttachedChild(role: "AXWindow", subrole: "AXDialog", modal: true, isSheetOfParent: false, parentIsMain: true))
        #expect(HandsWindows.isAttachedChild(role: "AXWindow", subrole: "AXFloatingWindow", modal: false, isSheetOfParent: false, parentIsMain: true))
        // A separate standard document window is NEVER treated as an attached child.
        #expect(!HandsWindows.isAttachedChild(role: "AXWindow", subrole: "AXStandardWindow", modal: false, isSheetOfParent: false, parentIsMain: true))
        // A dialog over a different main window does not belong to this parent.
        #expect(!HandsWindows.isAttachedChild(role: "AXWindow", subrole: "AXDialog", modal: true, isSheetOfParent: false, parentIsMain: false))
    }

    @Test(.timeLimit(.minutes(1))) func hubRoutesAttachedSheetWindowTargetWithoutUnknownTarget() async throws {
        final class SheetAwareExecutor: HandsLocalExecutor, @unchecked Sendable {
            let label = "Foveo for Mac"
            weak var hub: HandsHub?
            func targets() -> [JSONObject] {
                [["id": "window:122", "surface": "mac", "app": "Finder", "title": "inbox", "on_screen": true]]
            }
            func ownsTarget(_ target: String) -> Bool {
                target == "window:122" || target == "window:125"
            }
            func receive(_ command: JSONObject) {
                let id = command.string("id")
                let target = (command["input"] as? JSONObject)?.string("target") ?? ""
                let windowNum = Int(target.dropFirst("window:".count)) ?? 122
                hub?.localResult([
                    "command_id": id,
                    "ok": true,
                    "result": [
                        "generation": 1,
                        "binding": ["surface": "mac", "app": "Finder", "bundle": "com.apple.finder", "window": windowNum],
                        "outline": "window \"Go to Folder\" (Finder) [window:\(windowNum)]\n  textbox \"PathTextField\" [g1:e1] focused",
                    ] as JSONObject,
                ])
            }
        }
        let testHub = try await HandsTestHub()
        defer { testHub.stop() }
        try testHub.policy(["enabled": true])
        let local = SheetAwareExecutor()
        local.hub = testHub.hands
        testHub.hands.attach(local)

        // Targeting the attached sheet window:125 succeeds instead of returning unknown_target.
        let sheetReply = try await testHub.inbox.call("v1/hands/look", ["target": "window:125"])
        #expect(sheetReply.string("outline").contains("PathTextField"), "\(sheetReply)")

        // Targeting an unknown window still returns unknown_target.
        let missingReply = try await testHub.inbox.call("v1/hands/look", ["target": "window:999"], status: 404)
        #expect(missingReply["ok"] as? Bool == false, "\(missingReply)")
        #expect(missingReply.string("error") == "unknown_target", "\(missingReply)")
    }

    // MARK: NSOpenPanel row stability, remote panel service layers, and list scrolling

    @Test func ephemeralAppKitRowIdentifiersKeepStableFingerprintsWhileRealIdsStayDistinct() {
        // NSBrowser / NSOutlineView rows whose auto-generated _NS: IDs rotate still keep the same identity.
        let rowA = node(96_001, "AXRow", "inbox", identifier: "_NS:142")
        let rowB = node(96_002, "AXRow", "inbox", identifier: "_NS:198")
        #expect(rowA.fingerprint == rowB.fingerprint)
        // Different folder names still produce distinct fingerprints.
        let rowOther = node(96_003, "AXRow", "archive", identifier: "_NS:142")
        #expect(rowA.fingerprint != rowOther.fingerprint)
        // Explicit developer identifiers and buttons are never stripped.
        let explicitA = node(96_004, "AXRow", "inbox", identifier: "sidebar-inbox")
        let explicitB = node(96_005, "AXRow", "inbox", identifier: "main-inbox")
        #expect(explicitA.fingerprint != explicitB.fingerprint)
        let btnA = node(96_006, "AXButton", "Save", identifier: "_NS:10")
        let btnB = node(96_007, "AXButton", "Save", identifier: "_NS:11")
        #expect(btnA.fingerprint != btnB.fingerprint)
    }

    @Test func openAndSavePanelServiceLayerDoesNotOccludeItsHostPanel() {
        let panelFrame = CGRect(x: 200, y: 150, width: 720, height: 480)
        let serviceFrame = CGRect(x: 200, y: 180, width: 720, height: 420)
        let externalFrame = CGRect(x: 300, y: 200, width: 400, height: 300)
        let rows = [
            row(801, pid: 502, app: "com.apple.appkit.xpc.openAndSavePanelService", title: "Open and Save Panel Service", bounds: serviceFrame),
            row(803, pid: 601, app: "FakeHelper", title: "Save Panel Accessory View", bounds: serviceFrame),
            row(800, pid: 501, app: "TextEdit", title: "Open", bounds: panelFrame),
        ]
        #expect(HandsWindows.isPanelService(bundle: "com.apple.appkit.xpc.openAndSavePanelService"))
        #expect(!HandsWindows.isPanelService(bundle: ""))
        #expect(!HandsWindows.isPanelService(bundle: "com.apple.Notes"))

        let helpers = HandsWindows.panelServiceCompanions(of: panelFrame, rows: rows) { pid in
            if pid == 502 { return "com.apple.appkit.xpc.openAndSavePanelService" }
            if pid == 601 { return "com.example.spoofed" }
            return "com.apple.TextEdit"
        }
        // Only the verified XPC bundle is exempted; a spoofed window titled "Save Panel Accessory View" is NOT.
        #expect(helpers == [801])

        // Clicking inside the NSOpenPanel host window passes through its embedded XPC service layer.
        let legitRows = [rows[0], rows[2]]
        let point = CGPoint(x: 420, y: 320)
        let clear = HandsWindows.cover(at: point, in: legitRows, me: 1, window: 800, pid: 501,
                                       companions: [], panelHelpers: helpers, security: { _ in false })
        #expect(clear == .clear)

        // A spoofed foreign window titled "Save Panel Accessory View" STILL blocks as .covered.
        let spoofCovered = HandsWindows.cover(at: point, in: [rows[1], rows[2]], me: 1, window: 800, pid: 501,
                                              companions: [], panelHelpers: helpers, security: { _ in false })
        guard case .covered(let spoofBlocker) = spoofCovered else {
            Issue.record("Expected spoofed helper window to occlude panel")
            return
        }
        #expect(spoofBlocker.id == 803)

        // A real external app window on top STILL blocks as .covered.
        let blockedRows = [row(802, pid: 600, app: "Notes", title: "Notes", bounds: externalFrame)] + legitRows
        let covered = HandsWindows.cover(at: point, in: blockedRows, me: 1, window: 800, pid: 501,
                                         companions: [], panelHelpers: helpers, security: { _ in false })
        guard case .covered(let blocker) = covered else {
            Issue.record("Expected external app window to occlude panel")
            return
        }
        #expect(blocker.id == 802)

        // A security prompt always wins over panelHelpers.
        let sec = HandsWindows.cover(at: point, in: legitRows, me: 1, window: 800, pid: 501,
                                     companions: [], panelHelpers: helpers, security: { $0 == 502 })
        #expect(sec == .security)
    }

    @Test func rowFrameMatchingToleratesMinorHoverJitterWithoutWeakeningButtons() {
        let original = CGRect(x: 240, y: 300, width: 200, height: 22)
        let clickPoint = CGPoint(x: original.midX, y: original.midY)
        // Native row with 1.5pt hover highlight/width change stays valid while click point remains inside.
        let jittered = CGRect(x: 240, y: 301, width: 196, height: 24)
        #expect(HandsMacExecutor.clickFrameMatches(original: original, current: jittered, point: clickPoint, flexibleRow: true))
        // A row that genuinely scrolled away fails even in flexibleRow mode.
        let scrolled = CGRect(x: 240, y: 340, width: 200, height: 22)
        #expect(!HandsMacExecutor.clickFrameMatches(original: original, current: scrolled, point: clickPoint, flexibleRow: true))
        // Buttons keep strict exact-frame matching.
        #expect(HandsMacExecutor.clickFrameMatches(original: original, current: original, point: clickPoint, flexibleRow: false))
        #expect(!HandsMacExecutor.clickFrameMatches(original: original, current: jittered, point: clickPoint, flexibleRow: false))
    }

    @Test func scrollWheelDeltaComputesHonestDirectionsAndBounds() {
        let down = HandsMacExecutor.scrollWheelDelta(by: "page_down", viewportHeight: 400)
        #expect(down.pixels == -300 && down.pulses == 1)
        let up = HandsMacExecutor.scrollWheelDelta(by: "page_up", viewportHeight: 400)
        #expect(up.pixels == 300 && up.pulses == 1)
        let top = HandsMacExecutor.scrollWheelDelta(by: "top", viewportHeight: 400)
        #expect(top.pixels > 0 && top.pulses == 4)
        let bottom = HandsMacExecutor.scrollWheelDelta(by: "bottom", viewportHeight: 400)
        #expect(bottom.pixels < 0 && bottom.pulses == 4)
    }

    // MARK: Save and menu confirmation evidence

    @Test func documentSaveStateConfirmsRealDirtyClearsAndKeepsNoOpsUnconfirmed() {
        // AXEdited clearing from true to false confirms Save.
        let dirty = HandsObserved.DocumentSaveState(edited: true, title: "order-draft.txt", editedBadge: false, document: "file:///tmp/order-draft.txt")
        let clean = HandsObserved.DocumentSaveState(edited: false, title: "order-draft.txt", editedBadge: false, document: "file:///tmp/order-draft.txt")
        #expect(HandsObserved.DocumentSaveState.confirmedSave(before: dirty, after: clean) == "title_changed")

        // Titlebar "Edited" badge clearing confirms Save.
        let badgeBefore = HandsObserved.DocumentSaveState(edited: nil, title: "order-draft.txt — Edited", editedBadge: true, document: nil)
        let badgeAfter = HandsObserved.DocumentSaveState(edited: nil, title: "order-draft.txt", editedBadge: false, document: nil)
        #expect(HandsObserved.DocumentSaveState.confirmedSave(before: badgeBefore, after: badgeAfter) == "title_changed")

        // AXDocument transitioning to a saved file URL confirms Save via AX alone (no filesystem stat/xattr).
        let untitled = HandsObserved.DocumentSaveState(edited: false, title: "Untitled", editedBadge: false, document: nil)
        let savedDoc = HandsObserved.DocumentSaveState(edited: false, title: "order-draft.txt", editedBadge: false, document: "file:///Users/test/Documents/order-draft.txt")
        #expect(HandsObserved.DocumentSaveState.confirmedSave(before: untitled, after: savedDoc) == "title_changed")

        // Unreadable post-save badge state (nil) NEVER falsely confirms a cleared badge.
        let unreadableAfter = HandsObserved.DocumentSaveState(edited: nil, title: nil, editedBadge: nil, document: nil)
        #expect(HandsObserved.DocumentSaveState.confirmedSave(before: badgeBefore, after: unreadableAfter) == nil)

        // Genuine no-op (already clean, no title change, no AXDocument change) stays nil (unconfirmed).
        let synthetic = HandsObserved.DocumentSaveState(edited: false, title: "Document A", editedBadge: false, document: nil)
        #expect(HandsObserved.DocumentSaveState.confirmedSave(before: synthetic, after: synthetic) == nil)
    }

    @Test func menuItemEvidenceConfirmsTogglesAndDisablesWithoutConfirmingNoOps() {
        // "Make Plain Text" disappearing into "Make Rich Text" while Format menu stays live confirms.
        #expect(HandsObserved.menuItemEvidence(markBefore: "", markAfter: nil, itemStatus: "not_found", parentValid: true) == "receiver_changed")
        // "Save" becoming disabled confirms.
        #expect(HandsObserved.menuItemEvidence(markBefore: "", markAfter: nil, itemStatus: "disabled", parentValid: true) == "receiver_changed")
        // Checkmark toggling confirms.
        #expect(HandsObserved.menuItemEvidence(markBefore: "", markAfter: "✓", itemStatus: "ok", parentValid: true) == "checked_changed")
        // Unchanged menu item stays nil (unconfirmed).
        #expect(HandsObserved.menuItemEvidence(markBefore: "", markAfter: "", itemStatus: "ok", parentValid: true) == nil)
        // Unreadable mark reads or unresponsive menu lookups NEVER falsely confirm.
        #expect(HandsObserved.menuItemEvidence(markBefore: "✓", markAfter: nil, itemStatus: "ok", parentValid: true) == nil)
        #expect(HandsObserved.menuItemEvidence(markBefore: nil, markAfter: "✓", itemStatus: "ok", parentValid: true) == nil)
        #expect(HandsObserved.menuItemEvidence(markBefore: "", markAfter: nil, itemStatus: "app_not_responding", parentValid: true) == nil)
        // Invalid parent menu never confirms.
        #expect(HandsObserved.menuItemEvidence(markBefore: "", markAfter: nil, itemStatus: "not_found", parentValid: false) == nil)
    }

    // MARK: Terminal scrollback typing and Cmd+K guard

    @Test func terminalTailVerificationConfirmsTruncatedScrollbackAndRejectsDroppedCharacters() {
        let before = "user@mac ~ % ls\nfile1\nfile2\nuser@mac ~ %      \n\n"
        // Scrollback shifted (older line "user@mac ~ % ls" scrolled off) and grid padded with trailing spaces.
        let after = "file1\nfile2\nuser@mac ~ % echo hello world   \n\n"
        #expect(HandsMacExecutor.verifiedTerminalInsert(before: before, after: after, text: "echo hello world"))
        // Dropped characters still fail verification.
        let dropped = "file1\nfile2\nuser@mac ~ % echo helo world   \n\n"
        #expect(!HandsMacExecutor.verifiedTerminalInsert(before: before, after: dropped, text: "echo hello world"))
        // Unchanged buffer never verifies.
        #expect(!HandsMacExecutor.verifiedTerminalInsert(before: before, after: before, text: "echo hello"))
        // Multiline command that executed and produced output verifies when all lines appear in order.
        let ran = "file2\nuser@mac ~ % pwd\n/tmp/sandbox\nuser@mac ~ % \n"
        #expect(HandsMacExecutor.verifiedTerminalInsert(before: before, after: ran, text: "pwd\n"))
        // Missing second line in a multiline paste must NOT verify.
        #expect(!HandsMacExecutor.verifiedTerminalInsert(before: before, after: ran, text: "pwd\necho second\n"))
        // Requested trailing space must actually be present, not trimmed away.
        let noTrailingSpace = "file1\nfile2\nuser@mac ~ % echo"
        let withTrailingSpace = "file1\nfile2\nuser@mac ~ % echo   "
        #expect(!HandsMacExecutor.verifiedTerminalInsert(before: before, after: noTrailingSpace, text: "echo "))
        #expect(HandsMacExecutor.verifiedTerminalInsert(before: before, after: withTrailingSpace, text: "echo "))
    }

    @Test func terminalClearShortcutsAreNotFlaggedAsAccidentalRemovedText() {
        let before = HandsObserved(focus: "shell", valueCount: 1380, focusRole: "textbox")
        let after = HandsObserved(focus: "shell", valueCount: 35, focusRole: "textbox")
        // Cmd+K in Terminal clears scrollback intentionally.
        #expect(!HandsObserved.removedText(before: before, after: after, key: "Meta+k", bundle: "com.apple.Terminal"))
        #expect(!HandsObserved.removedText(before: before, after: after, key: "Control+u", bundle: "com.apple.Terminal"))
        #expect(!HandsObserved.removedText(before: before, after: after, key: "Control+l", bundle: "com.googlecode.iterm2"))
        // Cmd+K in TextEdit is NOT a clear shortcut, so large unexpected shrinkage still stops.
        #expect(HandsObserved.removedText(before: before, after: after, key: "Meta+k", bundle: "com.apple.TextEdit"))
        #expect(HandsObserved.removedText(before: before, after: after, key: "Enter", bundle: "com.apple.Terminal"))
    }

    // MARK: macOS Tahoe XPC Go to Folder key routing & clear-button labeling

    @Test func xpcGoToFolderAndSavePanelRouteNavigationKeysViaHIDTap() {
        let hostPid: pid_t = 501
        let navKeys = ["Enter", "Return", "Escape", "Tab", "ArrowDown", "ArrowUp", "ArrowLeft", "ArrowRight"]

        // 1. Attached SavePanel with nested Go to Folder (`location != nil`): all navigation/confirm/dismiss
        // keys (including Escape and arrows) route via HID tap (`recipient == nil`), while typing stays on PID.
        for key in navKeys {
            let recipient = HandsMacExecutor.keyEventRecipient(
                key: key, pid: hostPid, bundle: "com.apple.TextEdit",
                hasSavePanel: true, savePanelInFolderPicker: true,
                isGoToFolder: false, hasPanelServiceCompanion: false
            )
            #expect(recipient == nil, "Expected HID tap (nil) for \(key) in attached Go to Folder")
            #expect(HandsMacExecutor.SavePanel.folderAllowedKeys.contains(HandsRules.chord(key)),
                    "SavePanel.folderAllowedKeys must permit \(key)")
        }
        #expect(HandsMacExecutor.keyEventRecipient(
            key: "Meta+a", pid: hostPid, bundle: "com.apple.TextEdit",
            hasSavePanel: true, savePanelInFolderPicker: true,
            isGoToFolder: false, hasPanelServiceCompanion: false
        ) == hostPid)
        // Parent Save sheet keeps the tight key boundary (Tab and Meta+n remain blocked).
        #expect(!HandsMacExecutor.SavePanel.allowedKeys.contains("Tab"))
        #expect(!HandsMacExecutor.SavePanel.allowedKeys.contains(HandsRules.chord("Meta+n")))
        #expect(!HandsMacExecutor.SavePanel.folderAllowedKeys.contains(HandsRules.chord("Meta+n")))

        // Parent Save sheet (`location == nil`): only Cmd+Shift+G uses HID tap; Enter stays on PID.
        #expect(HandsMacExecutor.keyEventRecipient(
            key: "Meta+Shift+g", pid: hostPid, bundle: "com.apple.TextEdit",
            hasSavePanel: true, savePanelInFolderPicker: false,
            isGoToFolder: false, hasPanelServiceCompanion: false
        ) == nil)
        #expect(HandsMacExecutor.keyEventRecipient(
            key: "Enter", pid: hostPid, bundle: "com.apple.TextEdit",
            hasSavePanel: true, savePanelInFolderPicker: false,
            isGoToFolder: false, hasPanelServiceCompanion: false
        ) == hostPid)

        // 2. Standalone macOS Tahoe XPC Go to Folder window (`bound.panel == nil`):
        // detected by PathTextField/Go to Folder context, XPC bundle, or panel service overlap.
        #expect(HandsMacExecutor.isGoToFolderContext(windowTitle: "Go to Folder", fieldName: "", fieldIdentifier: "", fieldRole: "table"))
        #expect(HandsMacExecutor.isGoToFolderContext(windowTitle: "", fieldName: "PathTextField", fieldIdentifier: "PathTextField", fieldRole: "textbox"))
        #expect(!HandsMacExecutor.isGoToFolderContext(windowTitle: "Untitled.txt", fieldName: "Document", fieldIdentifier: "NSTextView", fieldRole: "textbox"))

        for key in navKeys + ["Meta+Shift+g"] {
            // Standalone Go to Folder window owned by TextEdit
            #expect(HandsMacExecutor.keyEventRecipient(
                key: key, pid: hostPid, bundle: "com.apple.TextEdit",
                hasSavePanel: false, savePanelInFolderPicker: false,
                isGoToFolder: true, hasPanelServiceCompanion: false
            ) == nil, "Expected HID tap for \(key) in standalone Go to Folder")
            // Directly attributed XPC openAndSavePanelService window
            #expect(HandsMacExecutor.keyEventRecipient(
                key: key, pid: 502, bundle: "com.apple.appkit.xpc.openAndSavePanelService",
                hasSavePanel: false, savePanelInFolderPicker: false,
                isGoToFolder: false, hasPanelServiceCompanion: false
            ) == nil, "Expected HID tap for \(key) in openAndSavePanelService")
            // Host window with XPC panel service companion layer
            #expect(HandsMacExecutor.keyEventRecipient(
                key: key, pid: hostPid, bundle: "com.apple.TextEdit",
                hasSavePanel: false, savePanelInFolderPicker: false,
                isGoToFolder: false, hasPanelServiceCompanion: true
            ) == nil, "Expected HID tap for \(key) in XPC companion panel")
        }

        // Ordinary TextEdit document window keeps PID routing for every navigation key.
        for key in navKeys {
            #expect(HandsMacExecutor.keyEventRecipient(
                key: key, pid: hostPid, bundle: "com.apple.TextEdit",
                hasSavePanel: false, savePanelInFolderPicker: false,
                isGoToFolder: false, hasPanelServiceCompanion: false
            ) == hostPid, "Ordinary document must keep PID routing for \(key)")
        }

        // Non-standard Go to Folder popover sitting inside a larger openAndSavePanelService window is detected.
        let panelServiceBounds = CGRect(x: 200, y: 150, width: 720, height: 480)
        let popoverBounds = CGRect(x: 320, y: 220, width: 420, height: 180)
        let serviceRows = [row(901, pid: 502, app: "com.apple.appkit.xpc.openAndSavePanelService", title: "Open and Save Panel Service", bounds: panelServiceBounds)]
        let bundleLookup: (pid_t) -> String = { $0 == 502 ? "com.apple.appkit.xpc.openAndSavePanelService" : "com.apple.TextEdit" }
        #expect(HandsWindows.hasPanelServiceOverlap(for: popoverBounds, isStandardWindow: false, rows: serviceRows, bundleOf: bundleLookup))
        #expect(!HandsWindows.hasPanelServiceOverlap(for: popoverBounds, isStandardWindow: true, rows: serviceRows, bundleOf: bundleLookup))
    }

    @Test func clearButtonInsideTextOrPathFieldIsLabeledClearNeverClose() {
        let executor = HandsMacExecutor(liveInput: false)
        let pathField = node(96_100, "AXTextField", "PathTextField", identifier: "PathTextField")
        let comboField = node(96_101, "AXComboBox", "Go to Folder", identifier: "GoToFolderCombo")
        let searchField = node(96_102, "AXTextField", "Search", subrole: "AXSearchField")
        let windowNode = node(96_103, "AXWindow", "Go to Folder", subrole: "AXDialog")
        let sheetNode = node(96_104, "AXSheet", "")

        // PathTextField's ⊗ clear button exposed as AXCloseButton or "Close" must be labeled "Clear".
        let closeSubroleInPath = node(96_110, "AXButton", "Close", subrole: "AXCloseButton")
        var cut = false
        let renderedPathClear = executor.line(closeSubroleInPath, ref: "g1:e5", parents: [windowNode, pathField], truncated: &cut)
        #expect(renderedPathClear == "button \"Clear\" [g1:e5]", "\(renderedPathClear)")
        #expect(!renderedPathClear.contains("Close"))
        #expect(HandsAX.isFieldClearButton(axRole: "AXButton", subrole: "AXCloseButton", name: "Close", ancestors: [("AXTextField", ""), ("AXWindow", "AXDialog")]))

        // Explicit AXClearButton subrole always labels as "Clear" even without ancestors.
        #expect(HandsAX.label(title: nil, description: nil, titleText: nil, value: nil, placeholder: nil, help: nil,
                              axRole: "AXButton", subrole: "AXClearButton") == "Clear")
        #expect(HandsAX.normalizedButtonLabel(axRole: "AXButton", subrole: "AXClearButton", name: "Close", ancestors: []) == "Clear")

        // Clear button inside AXComboBox or AXSearchField with "Close", "cancel", or clear identifier -> "Clear".
        let closeNamedInCombo = node(96_111, "AXButton", "Close")
        #expect(executor.line(closeNamedInCombo, ref: "g1:e6", parents: [comboField], truncated: &cut) == "button \"Clear\" [g1:e6]")
        let cancelInSearch = node(96_112, "AXButton", "cancel")
        #expect(executor.line(cancelInSearch, ref: "g1:e7", parents: [searchField], truncated: &cut) == "button \"Clear\" [g1:e7]")
        let idClearInPath = node(96_113, "AXButton", "", identifier: "clearButton")
        #expect(executor.line(idClearInPath, ref: "g1:e8", parents: [pathField], truncated: &cut) == "button \"Clear\" [g1:e8]")

        // A real window close button or dialog Close button outside a text field keeps "Close".
        let windowClose = node(96_114, "AXButton", "Close", subrole: "AXCloseButton")
        #expect(executor.line(windowClose, ref: "g1:e9", parents: [windowNode], truncated: &cut) == "button \"Close\" [g1:e9]")
        #expect(!HandsAX.isFieldClearButton(axRole: "AXButton", subrole: "AXCloseButton", name: "Close", ancestors: [("AXWindow", "AXStandardWindow")]))
        let dialogClose = node(96_115, "AXButton", "Close")
        #expect(executor.line(dialogClose, ref: "g1:e10", parents: [sheetNode], truncated: &cut) == "button \"Close\" [g1:e10]")

        // Sibling ⊗ clear button placed directly beside PathTextField inside a Go to Folder dialog -> "Clear".
        #expect(HandsAX.isAdjacentToPathField(
            containerRole: "AXSheet", containerSubrole: "", containerTitle: "Go to Folder",
            siblingFields: [("AXTextField", "PathTextField", "PathTextField")]
        ))
        #expect(HandsAX.isAdjacentToPathField(
            containerRole: "AXWindow", containerSubrole: "AXDialog", containerTitle: "Go to Folder",
            siblingFields: [("AXTextField", "", "")]
        ))
        // Standard document window or dialog without a PathTextField sibling never triggers sibling clear relabeling.
        #expect(!HandsAX.isAdjacentToPathField(
            containerRole: "AXWindow", containerSubrole: "AXStandardWindow", containerTitle: "Go to Folder",
            siblingFields: [("AXTextField", "PathTextField", "PathTextField")]
        ))
        #expect(!HandsAX.isAdjacentToPathField(
            containerRole: "AXWindow", containerSubrole: "AXDialog", containerTitle: "Confirm",
            siblingFields: [("AXTextField", "Name", "NameField")]
        ))
        #expect(HandsAX.isFieldClearButton(
            axRole: "AXButton", subrole: "AXCloseButton", name: "Close",
            ancestors: [("AXSheet", "")], adjacentToPathField: true
        ))
        let renderedSiblingClear = executor.line(
            closeSubroleInPath, ref: "g1:e11", parents: [sheetNode], adjacentToPathField: true, truncated: &cut
        )
        #expect(renderedSiblingClear == "button \"Clear\" [g1:e11]", "\(renderedSiblingClear)")
    }

    // MARK: Run 4 regressions — Replace alerts, Save Where: summary, sheet ownership, standalone NSOpenPanel, canvas stroke, Notes & Finder Icon View

    @Test func saveReplaceAlertWindowDetectionFindsHostAndXPCAlertsAndIgnoresHelpers() {
        let hostPid: pid_t = 501
        let xpcPid: pid_t = 502
        let otherPid: pid_t = 600
        let bundleLookup: (pid_t) -> String = { pid in
            if pid == xpcPid { return "com.apple.appkit.xpc.openAndSavePanelService" }
            if pid == hostPid { return "com.apple.Preview" }
            return "com.apple.Notes"
        }
        let beforeRows = [
            row(100, pid: Int(hostPid), app: "Preview", title: "photo.png"),
            row(101, pid: Int(xpcPid), app: "Open and Save Panel Service", title: "Open and Save Panel Service"),
        ]
        let beforeIDs = HandsWindows.alertWindowIDs(pid: hostPid, rows: beforeRows, bundleOf: bundleLookup)
        #expect(beforeIDs.app == [100])
        #expect(beforeIDs.panelService == [101])

        let panelFrame = CGRect(x: 100, y: 100, width: 600, height: 400)
        // 1. Host-owned modal Replace alert (e.g. window:184 at modal layer 8) is detected immediately.
        let hostAlertRows = [
            row(184, pid: Int(hostPid), app: "Preview", title: "", layer: 8, bounds: CGRect(x: 340, y: 260, width: 420, height: 180)),
        ] + beforeRows
        let detectedHost = HandsWindows.newAlertWindow(
            pid: hostPid, boundID: 100, beforeAppIDs: beforeIDs.app, beforePanelServiceIDs: beforeIDs.panelService,
            rows: hostAlertRows, panelFrame: panelFrame, bundleOf: bundleLookup
        )
        #expect(detectedHost?.id == 184 && detectedHost?.pid == hostPid)
        let modalInfo = HandsWindows.modalInfo(id: 184, in: hostAlertRows)
        #expect(modalInfo?.id == 184 && modalInfo?.pid == hostPid)

        // 2. XPC openAndSavePanelService Replace alert overlapping the current panel (e.g. window:199) is detected.
        let xpcAlertRows = [
            row(199, pid: Int(xpcPid), app: "Open and Save Panel Service", title: "", layer: 8, bounds: CGRect(x: 340, y: 260, width: 420, height: 180)),
        ] + beforeRows
        let detectedXPC = HandsWindows.newAlertWindow(
            pid: hostPid, boundID: 100, beforeAppIDs: beforeIDs.app, beforePanelServiceIDs: beforeIDs.panelService,
            rows: xpcAlertRows, panelFrame: panelFrame, bundleOf: bundleLookup
        )
        #expect(detectedXPC?.id == 199 && detectedXPC?.pid == xpcPid)

        // 2b. An unrelated XPC service alert far from this panel (or with no active panel) is NEVER adopted.
        let distantXPCAlertRows = [
            row(205, pid: Int(xpcPid), app: "Open and Save Panel Service", title: "", layer: 8, bounds: CGRect(x: 1600, y: 900, width: 420, height: 180)),
        ] + beforeRows
        #expect(HandsWindows.newAlertWindow(
            pid: hostPid, boundID: 100, beforeAppIDs: beforeIDs.app, beforePanelServiceIDs: beforeIDs.panelService,
            rows: distantXPCAlertRows, panelFrame: panelFrame, bundleOf: bundleLookup
        ) == nil)
        #expect(HandsWindows.newAlertWindow(
            pid: hostPid, boundID: 100, beforeAppIDs: beforeIDs.app, beforePanelServiceIDs: beforeIDs.panelService,
            rows: xpcAlertRows, panelFrame: nil, bundleOf: bundleLookup
        ) == nil)

        // 3. Helper accessory views and unrelated apps never falsely trigger alert detection.
        let noiseRows = [
            row(200, pid: Int(xpcPid), app: "Open and Save Panel Service", title: "Save Panel Accessory View", layer: 0),
            row(201, pid: Int(otherPid), app: "Notes", title: "Notes", layer: 0),
        ] + beforeRows
        #expect(HandsWindows.newAlertWindow(
            pid: hostPid, boundID: 100, beforeAppIDs: beforeIDs.app, beforePanelServiceIDs: beforeIDs.panelService,
            rows: noiseRows, panelFrame: panelFrame, bundleOf: bundleLookup
        ) == nil)
    }

    @Test func savePanelWhereSummaryIdentifiesDestinationPopupAndFormatsPath() {
        // Where:/directory popups match while Format/Encoding/Sort/View popups are excluded.
        #expect(HandsMacExecutor.SavePanel.isWherePopUp(axRole: "AXPopUpButton", name: "Where:", identifier: "", said: "Where:", titleLabel: nil))
        #expect(HandsMacExecutor.SavePanel.isWherePopUp(axRole: "AXPopUpButton", name: "inbox", identifier: "NSNavDirectoryPopup", said: "", titleLabel: nil))
        #expect(HandsMacExecutor.SavePanel.isWherePopUp(axRole: "AXPopUpButton", name: "View", identifier: "NSNavDirectoryPopup", said: "", titleLabel: nil))
        #expect(HandsMacExecutor.SavePanel.isWherePopUp(axRole: "AXPopUpButton", name: "t", identifier: "", said: "", titleLabel: "Where:"))
        #expect(HandsMacExecutor.SavePanel.isWherePopUp(axRole: "AXPopUpButton", name: "Format", identifier: "", said: "", titleLabel: "Where:"))
        #expect(!HandsMacExecutor.SavePanel.isWherePopUp(axRole: "AXPopUpButton", name: "PNG", identifier: "", said: "Format:", titleLabel: "Format:"))
        #expect(!HandsMacExecutor.SavePanel.isWherePopUp(axRole: "AXPopUpButton", name: "Unicode (UTF-8)", identifier: "", said: "Plain Text Encoding", titleLabel: nil))
        #expect(!HandsMacExecutor.SavePanel.isWherePopUp(axRole: "AXPopUpButton", name: "Name", identifier: "", said: "Sort by", titleLabel: nil))

        // Concise summary line always exposes folder name and decoded file path when available.
        #expect(HandsMacExecutor.SavePanel.formatDestinationSummary(folder: "inbox", path: nil) == "Where: inbox")
        #expect(HandsMacExecutor.SavePanel.formatDestinationSummary(folder: "t", path: "file:///var/folders/xx/t") == "Where: t (path: /var/folders/xx/t)")
        #expect(HandsMacExecutor.SavePanel.formatDestinationSummary(folder: nil, path: "/var/folders/xx/t") == "Where: /var/folders/xx/t")
        #expect(HandsMacExecutor.SavePanel.formatDestinationSummary(folder: nil, path: nil) == nil)
    }

    @Test func attachedSheetChildOwnershipAndFocusBindingPreventFocusElsewhere() {
        // Child inside an AXSheet has AXTopLevelUIElement == sheet while AXWindow == parent document.
        #expect(HandsAX.belongsCheck(isSame: false, hasTop: true, topMatches: true, hasOwner: true, ownerMatches: false, windowIsSheet: true, isInsideWindow: true))
        // Parent document never claims a sheet's child when AXTopLevelUIElement != parent document.
        #expect(!HandsAX.belongsCheck(isSame: false, hasTop: true, topMatches: false, hasOwner: true, ownerMatches: true, windowIsSheet: false, isInsideWindow: true))
        // Sheet never claims an unrelated sibling document's child.
        #expect(!HandsAX.belongsCheck(isSame: false, hasTop: true, topMatches: false, hasOwner: true, ownerMatches: false, windowIsSheet: true, isInsideWindow: false))
        // Normal document child matches document window.
        #expect(HandsAX.belongsCheck(isSame: false, hasTop: true, topMatches: true, hasOwner: true, ownerMatches: true, windowIsSheet: false, isInsideWindow: true))

        // Targeting an attached sheet directly passes focus whether macOS reports the sheet or its parent as AXFocusedWindow.
        #expect(HandsMacExecutor.sheetFocusMatches(boundIsSheet: true, focusedEqualsBound: true, focusedIDMatchesBound: true, boundIsSheetOfFocused: false))
        #expect(HandsMacExecutor.sheetFocusMatches(boundIsSheet: true, focusedEqualsBound: false, focusedIDMatchesBound: false, boundIsSheetOfFocused: true))
        #expect(!HandsMacExecutor.sheetFocusMatches(boundIsSheet: true, focusedEqualsBound: false, focusedIDMatchesBound: false, boundIsSheetOfFocused: false))
        #expect(!HandsMacExecutor.sheetFocusMatches(boundIsSheet: false, focusedEqualsBound: false, focusedIDMatchesBound: false, boundIsSheetOfFocused: true))
    }

    @Test func standaloneOpenAndSavePanelRoutesShortcutAndNavigationKeysViaHIDTap() {
        let hostPid: pid_t = 501
        // Standalone TextEdit NSOpenPanel ("Open" dialog with Cancel, Open, and sidebar/browser) is detected.
        #expect(HandsMacExecutor.isStandaloneFilePanelWindow(
            bundle: "com.apple.TextEdit", windowIdentifier: "open-panel", windowTitle: "Open",
            windowSubrole: "AXDialog", hasCancelButton: false, hasConfirmButton: false, hasFilePanelControl: false
        ))
        #expect(HandsMacExecutor.isStandaloneFilePanelWindow(
            bundle: "com.apple.TextEdit", windowIdentifier: "", windowTitle: "Open",
            windowSubrole: "AXStandardWindow", hasCancelButton: true, hasConfirmButton: true, hasFilePanelControl: true
        ))
        // Ordinary document window (even titled "Open") is never misclassified as a standalone file panel.
        #expect(!HandsMacExecutor.isStandaloneFilePanelWindow(
            bundle: "com.apple.TextEdit", windowIdentifier: "", windowTitle: "Open",
            windowSubrole: "AXStandardWindow", hasCancelButton: false, hasConfirmButton: false, hasFilePanelControl: false
        ))
        #expect(!HandsMacExecutor.isStandaloneFilePanelWindow(
            bundle: "com.apple.TextEdit", windowIdentifier: "", windowTitle: "Confirm",
            windowSubrole: "AXDialog", hasCancelButton: true, hasConfirmButton: true, hasFilePanelControl: false
        ))

        let routedKeys = ["Meta+Shift+g", "Escape", "Enter", "Return", "Tab", "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight"]
        for key in routedKeys {
            #expect(HandsMacExecutor.keyEventRecipient(
                key: key, pid: hostPid, bundle: "com.apple.TextEdit",
                hasSavePanel: false, savePanelInFolderPicker: false,
                isGoToFolder: false, hasPanelServiceCompanion: false,
                isStandaloneFilePanel: true
            ) == nil, "Expected HID tap (nil) for \(key) in standalone NSOpenPanel")
        }
        // Typing shortcuts like Meta+a stay on host PID even inside a standalone file panel.
        #expect(HandsMacExecutor.keyEventRecipient(
            key: "Meta+a", pid: hostPid, bundle: "com.apple.TextEdit",
            hasSavePanel: false, savePanelInFolderPicker: false,
            isGoToFolder: false, hasPanelServiceCompanion: false,
            isStandaloneFilePanel: true
        ) == hostPid)
    }

    @Test func canvasStrokeVerificationAndNamedSystemAlertOcclusionMessage() throws {
        // 1. Document becoming dirty (AXEdited or Edited badge) confirms a stroke.
        let clean = HandsObserved.DocumentSaveState(edited: false, title: "photo.png", editedBadge: false, document: "file:///tmp/photo.png")
        let dirty = HandsObserved.DocumentSaveState(edited: true, title: "photo.png — Edited", editedBadge: true, document: "file:///tmp/photo.png")
        #expect(HandsObserved.DocumentSaveState.confirmedDirty(before: clean, after: dirty) == "title_changed")
        #expect(HandsObserved.DocumentSaveState.confirmedDirty(before: clean, after: clean) == nil)
        #expect(HandsObserved.DocumentSaveState.confirmedDirty(before: dirty, after: dirty) == nil)
        #expect(HandsObserved.strokeEvidence(
            pointerEvidence: nil, dirtyBefore: clean, dirtyAfter: dirty, pixelsChanged: nil,
            completedCleanly: true, interrupted: false, targetVerifiedFocused: true, isNonAXCanvas: true
        ) == "title_changed")

        // 2. Canvas pixel diff detects drawn strokes and rejects identical frames.
        func makeCanvas(drawStroke: Bool) throws -> CGImage {
            let ctx = try #require(CGContext(
                data: nil, width: 40, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
            if drawStroke {
                ctx.setStrokeColor(CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1))
                ctx.setLineWidth(3)
                ctx.move(to: CGPoint(x: 5, y: 20))
                ctx.addLine(to: CGPoint(x: 35, y: 20))
                ctx.strokePath()
            }
            return try #require(ctx.makeImage())
        }
        let blank = try makeCanvas(drawStroke: false)
        let drawn = try makeCanvas(drawStroke: true)
        #expect(!HandsShot.pixelsDiffer(blank, blank))
        #expect(HandsShot.pixelsDiffer(blank, drawn))
        #expect(HandsObserved.strokeEvidence(
            pointerEvidence: nil, dirtyBefore: dirty, dirtyAfter: dirty, pixelsChanged: true,
            completedCleanly: true, interrupted: false, targetVerifiedFocused: true, isNonAXCanvas: true
        ) == "display_changed")

        // 3. Verified-focus non-AX canvas confirms cleanly when Screen Recording is off; capture failures
        // when Screen Recording is on, interrupted/occluded strokes, and zero-pixel-diff strokes stay unconfirmed.
        #expect(HandsObserved.isNonAXCanvas(axRole: "AXImage", role: "img", readable: true, inMenu: false))
        #expect(HandsObserved.isNonAXCanvas(axRole: "AXGroup", role: "group", readable: true, inMenu: false))
        #expect(!HandsObserved.isNonAXCanvas(axRole: "AXButton", role: "button", readable: true, inMenu: false))
        #expect(!HandsObserved.isNonAXCanvas(axRole: "AXImage", role: "img", readable: true, inMenu: true))
        #expect(HandsObserved.strokeEvidence(
            pointerEvidence: nil, dirtyBefore: dirty, dirtyAfter: dirty, pixelsChanged: nil,
            screenRecordingAvailable: false,
            completedCleanly: true, interrupted: false, targetVerifiedFocused: true, isNonAXCanvas: true
        ) == "display_changed")
        #expect(HandsObserved.strokeEvidence(
            pointerEvidence: nil, dirtyBefore: dirty, dirtyAfter: dirty, pixelsChanged: nil,
            screenRecordingAvailable: true,
            completedCleanly: true, interrupted: false, targetVerifiedFocused: true, isNonAXCanvas: true
        ) == nil)
        #expect(HandsObserved.strokeEvidence(
            pointerEvidence: nil, dirtyBefore: clean, dirtyAfter: dirty, pixelsChanged: false,
            screenRecordingAvailable: true,
            completedCleanly: true, interrupted: false, targetVerifiedFocused: true, isNonAXCanvas: true
        ) == nil)
        #expect(HandsObserved.strokeEvidence(
            pointerEvidence: nil, dirtyBefore: clean, dirtyAfter: dirty, pixelsChanged: true,
            completedCleanly: true, interrupted: true, targetVerifiedFocused: true, isNonAXCanvas: true
        ) == nil)
        #expect(HandsObserved.strokeEvidence(
            pointerEvidence: nil, dirtyBefore: clean, dirtyAfter: dirty, pixelsChanged: true,
            completedCleanly: false, interrupted: false, targetVerifiedFocused: true, isNonAXCanvas: true
        ) == nil)

        // 4. UserNotificationCenter alert occlusion produces an actionable message naming the system alert.
        let previewFrame = CGRect(x: 100, y: 100, width: 800, height: 600)
        let alertBounds = CGRect(x: 350, y: 260, width: 320, height: 140)
        let rows = [
            row(950, pid: 700, app: "UserNotificationCenter", title: "", layer: 10, bounds: alertBounds),
            row(900, pid: 501, app: "Preview", title: "photo.png", layer: 0, bounds: previewFrame),
        ]
        let pt = CGPoint(x: 420, y: 310)
        #expect(HandsWindows.cover(at: pt, in: rows, me: 1, window: 900, pid: 501, companions: [], security: { $0 == 700 }) == .security)
        let blocker = HandsWindows.securityBlocker(at: pt, in: rows, me: 1, window: 900, security: { $0 == 700 })
        #expect(blocker?.app == "UserNotificationCenter")
        let message = HandsWindows.describeSecurityBlocker(blocker, over: previewFrame)
        #expect(message.contains("UserNotificationCenter"), "\(message)")
        #expect(message.contains("macOS system alert"), "\(message)")
        #expect(message.contains("covering the target"), "\(message)")
    }

    @Test func notesRichTextInsertNewNoteStateAndFinderIconViewSelection() {
        // 1. Apple Notes multiline type verification accepts rich-text newline/separator/checklist normalization
        // while still rejecting dropped characters, dropped lines, or unchanged values.
        let fourLines = "Weekly Groceries\nMilk\nEggs\nBread"
        #expect(HandsMacExecutor.verifiedRichTextInsert(before: "", after: fourLines + "\n", expected: fourLines, text: fourLines))
        #expect(HandsMacExecutor.verifiedRichTextInsert(before: "", after: "Weekly Groceries\u{2028}Milk\u{2029}Eggs\r\nBread", expected: fourLines, text: fourLines))
        #expect(HandsMacExecutor.verifiedRichTextInsert(before: "", after: "Weekly\u{00A0}Groceries\n\u{FFFC}Milk\n\u{FFFC}Eggs\n\u{FFFC}Bread\n", expected: "Weekly Groceries\nMilk\nEggs\nBread", text: fourLines))
        #expect(!HandsMacExecutor.verifiedRichTextInsert(before: "", after: "Weekly Groceries\nMilk\nEggs\n", expected: fourLines, text: fourLines))
        #expect(!HandsMacExecutor.verifiedRichTextInsert(before: "", after: "Weekly Groceris\nMilk\nEggs\nBread\n", expected: fourLines, text: fourLines))
        #expect(!HandsMacExecutor.verifiedRichTextInsert(before: fourLines, after: fourLines, expected: fourLines + "\nMore", text: "\nMore"))
        // Semantic joiners (ZWJ/ZWNJ) and requested leading/trailing newlines are strictly preserved.
        #expect(!HandsMacExecutor.verifiedRichTextInsert(before: "", after: "👩💻", expected: "👩‍💻", text: "👩‍💻"))
        #expect(HandsMacExecutor.verifiedRichTextInsert(before: "", after: "👩‍💻\n", expected: "👩‍💻", text: "👩‍💻"))
        #expect(!HandsMacExecutor.verifiedRichTextInsert(before: "", after: "Body", expected: "\nBody", text: "\nBody"))

        // 2. Apple Notes "New Note" press confirms when title, note count, selection, focus, or body updates.
        let beforeNotes = HandsObserved.NotesState(
            title: "Old Note", focus: "btn#1", focusRole: "button", focusValue: nil,
            noteCount: 2, selectedNotes: ["Old Note#1"]
        )
        var addedNote = beforeNotes
        addedNote.noteCount = 3
        addedNote.selectedNotes = ["New Note#2"]
        #expect(HandsObserved.NotesState.confirmedChange(before: beforeNotes, after: addedNote) == "selection_changed")
        var focusedBody = beforeNotes
        focusedBody.focus = "AXTextArea||Note Body Text View#3"
        focusedBody.focusRole = "textbox"
        #expect(HandsObserved.NotesState.confirmedChange(before: beforeNotes, after: focusedBody) == "focus_changed")
        #expect(HandsObserved.NotesState.confirmedChange(before: beforeNotes, after: beforeNotes) == nil)

        // 3. Finder Icon View single-selection falls back to AXSelectedChildren when AXSelectedRows is empty `[]`,
        // while keeping multi-selection and empty selection safely rejected.
        #expect(HandsMacExecutor.singleSelected(rows: [String](), children: ["icon-a"]) == "icon-a")
        #expect(HandsMacExecutor.singleSelected(rows: nil as [String]?, children: ["icon-a"]) == "icon-a")
        #expect(HandsMacExecutor.singleSelected(rows: ["row-a"], children: ["row-a", "row-b"]) == "row-a")
        #expect(HandsMacExecutor.singleSelected(rows: [String](), children: ["icon-a", "icon-b"]) == nil)
        #expect(HandsMacExecutor.singleSelected(rows: ["row-a", "row-b"], children: ["icon-a"]) == nil)
        #expect(HandsMacExecutor.singleSelected(rows: [String](), children: [String]()) == nil)

        // 4. Finder Icon View press confirmation accepts single-selected container or direct AXSelected,
        // while rejecting multi-selection and renamed targets.
        #expect(HandsMacExecutor.finderIconSelectionConfirmed(
            containerSelectedMatchesTarget: true, directSelectedAttribute: nil,
            containerSelectionCount: 1, targetNameBefore: "draft-v1.txt", targetNameAfter: "draft-v1.txt"
        ))
        #expect(HandsMacExecutor.finderIconSelectionConfirmed(
            containerSelectedMatchesTarget: false, directSelectedAttribute: true,
            containerSelectionCount: 0, targetNameBefore: "draft-v1.txt", targetNameAfter: "draft-v1.txt"
        ))
        #expect(!HandsMacExecutor.finderIconSelectionConfirmed(
            containerSelectedMatchesTarget: false, directSelectedAttribute: true,
            containerSelectionCount: 2, targetNameBefore: "draft-v1.txt", targetNameAfter: "draft-v1.txt"
        ))
        #expect(!HandsMacExecutor.finderIconSelectionConfirmed(
            containerSelectedMatchesTarget: true, directSelectedAttribute: true,
            containerSelectionCount: 1, targetNameBefore: "draft-v1.txt", targetNameAfter: "keep-here.txt"
        ))
        #expect(!HandsMacExecutor.finderIconSelectionConfirmed(
            containerSelectedMatchesTarget: false, directSelectedAttribute: false,
            containerSelectionCount: 0, targetNameBefore: "draft-v1.txt", targetNameAfter: "draft-v1.txt"
        ))
    }

    // MARK: Run 5 regressions — Chrome Mac AX privacy, Preview post-Go-To-Folder focus, open/menu confirmations

    @Test func chromeAXPrivacyRedactsSensitiveCheckoutMetadataLabelGroupsAndInactiveTabs() {
        // 1. All 5 Checkout sensitive fields (by label, autocomplete token, or DOM id) classify as private.
        for meta in [
            ["Password"], ["Card number"], ["Expiry"], ["CVC"], ["One-time code"],
            ["current-password"], ["cc-number"], ["cc-exp"], ["cc-csc"], ["one-time-code"],
            ["", "cc_exp_month"], ["", "otpCode"],
        ] {
            #expect(HandsAX.isPrivateFieldMetadata(meta), "Expected private metadata for \(meta)")
        }
        // Ordinary fields stay visible and editable, and explicitly titled fields never fall back to arbitrary sibling group text.
        for safe in [["Delivery note"], ["Notes"], ["Search contacts"], ["Email address"]] {
            #expect(!HandsAX.isPrivateFieldMetadata(safe), "Did not expect private metadata for \(safe)")
        }
        #expect(HandsAX.shouldReadEnclosingLabelFallback(field: true, alreadySensitive: false, titled: false, hasTitleElementLabels: false))
        #expect(!HandsAX.shouldReadEnclosingLabelFallback(field: true, alreadySensitive: false, titled: true, hasTitleElementLabels: false))
        #expect(!HandsAX.shouldReadEnclosingLabelFallback(field: true, alreadySensitive: false, titled: false, hasTitleElementLabels: true))
        #expect(!HandsAX.shouldReadEnclosingLabelFallback(field: false, alreadySensitive: false, titled: false, hasTitleElementLabels: false))

        // 2. Chromium `<label>Card number<input value="macsample1"></label>` AccName echo is sanitized.
        #expect(HandsAX.sanitizeLabelGroupName("Card number macsample1", passiveText: "Card number", childValues: ["macsample1"]) == "Card number")
        #expect(HandsAX.sanitizeLabelGroupName("Expiry macsample2", passiveText: "Expiry", childValues: ["macsample2"]) == "Expiry")
        #expect(HandsAX.sanitizeLabelGroupName("CVC macsample3", passiveText: nil, childValues: ["macsample3"]) == "")
        #expect(HandsAX.sanitizeLabelGroupName("One-time code macsample4", passiveText: nil, childValues: []) == "")
        #expect(HandsAX.sanitizeLabelGroupName("Delivery note", passiveText: "Delivery note", childValues: []) == "Delivery note")

        // 3. Chrome/Chromium tab role descriptions and inactive-tab `find:` privacy guard.
        for desc in ["tab", "pinned tab", "tab, pinned", "tab button", "Pinned Tab"] {
            #expect(HandsAX.isTabRoleDescription(desc), "Expected tab role description for \(desc)")
        }
        #expect(!HandsAX.isTabRoleDescription("button"))
        #expect(!HandsAX.isTabRoleDescription("text field"))

        // Short probes ("a", "ma") and unrelated page searches ("Delivery") never expose inactive tabs.
        #expect(!HandsMacExecutor.allowsInactiveBrowserTabInFind(want: "a", tabName: "macsample5", match: .contains))
        #expect(!HandsMacExecutor.allowsInactiveBrowserTabInFind(want: "ma", tabName: "macsample5", match: .contains))
        #expect(!HandsMacExecutor.allowsInactiveBrowserTabInFind(want: "Delivery", tabName: "macsample5", match: .contains))
        // Explicit tab-title queries (>= 3 chars) can still locate a specifically requested tab.
        #expect(HandsMacExecutor.allowsInactiveBrowserTabInFind(want: "PrivateMail", tabName: "PrivateMail", match: .contains))
    }

    @Test func previewExportPostGoToFolderFocusCoOwnershipAndOpenMenuConfirmation() {
        // 1. Attached Export/Save sheet & lingering post-Go-To-Folder transition window co-own focus safely.
        #expect(HandsMacExecutor.panelTransitionFocusMatches(
            hasPanelContext: true, activeEqualsBoundOrSheet: false, activeIsSheetIDOfBound: true,
            activeIsPanelService: false, activeIsSamePID: true, activeSubrole: "", activeVisible: true, boundOrParentIsMain: true
        ))
        // Lingering dismissed Go to Folder window (same PID, no longer on-screen, parent window still main) -> valid.
        #expect(HandsMacExecutor.panelTransitionFocusMatches(
            hasPanelContext: true, activeEqualsBoundOrSheet: false, activeIsSheetIDOfBound: false,
            activeIsPanelService: false, activeIsSamePID: true, activeSubrole: "AXDialog", activeVisible: false, boundOrParentIsMain: true
        ))
        // Verified XPC openAndSavePanelService companion -> valid.
        #expect(HandsMacExecutor.panelTransitionFocusMatches(
            hasPanelContext: true, activeEqualsBoundOrSheet: false, activeIsSheetIDOfBound: false,
            activeIsPanelService: true, activeIsSamePID: false, activeSubrole: "", activeVisible: true, boundOrParentIsMain: true
        ))
        // Sibling AXStandardWindow (e.g. Doc B while targeting Doc A) is NEVER allowed to co-own focus.
        #expect(!HandsMacExecutor.panelTransitionFocusMatches(
            hasPanelContext: true, activeEqualsBoundOrSheet: false, activeIsSheetIDOfBound: false,
            activeIsPanelService: false, activeIsSamePID: true, activeSubrole: "AXStandardWindow", activeVisible: true, boundOrParentIsMain: true
        ))
        // Non-panel document window never co-owns an unrelated auxiliary window.
        #expect(!HandsMacExecutor.panelTransitionFocusMatches(
            hasPanelContext: false, activeEqualsBoundOrSheet: false, activeIsSheetIDOfBound: false,
            activeIsPanelService: false, activeIsSamePID: true, activeSubrole: "AXDialog", activeVisible: false, boundOrParentIsMain: true
        ))
        // Bound window not main never claims a lingering transition window.
        #expect(!HandsMacExecutor.panelTransitionFocusMatches(
            hasPanelContext: true, activeEqualsBoundOrSheet: false, activeIsSheetIDOfBound: false,
            activeIsPanelService: false, activeIsSamePID: true, activeSubrole: "AXDialog", activeVisible: false, boundOrParentIsMain: false
        ))

        // 2. Document-based app open (e.g. Preview with no open document) confirms cleanly when launched or frontmost.
        #expect(HandsMacExecutor.openWithoutWindowEvidence(isAppOpen: true, wasRunning: false, appRunning: true, isFrontmost: false) == "focus_changed")
        #expect(HandsMacExecutor.openWithoutWindowEvidence(isAppOpen: true, wasRunning: true, appRunning: true, isFrontmost: true) == "focus_changed")
        #expect(HandsMacExecutor.openWithoutWindowEvidence(isAppOpen: true, wasRunning: true, appRunning: true, isFrontmost: false) == nil)
        #expect(HandsMacExecutor.openWithoutWindowEvidence(isAppOpen: false, wasRunning: false, appRunning: true, isFrontmost: true) == nil)
        #expect(HandsMacExecutor.openWithoutWindowEvidence(isAppOpen: true, wasRunning: false, appRunning: false, isFrontmost: false) == nil)

        // 3. Menu commands revealing in-window controls (Find & Replace bar, Markup Toolbar) confirm cleanly,
        // while unchanged controls or partial walks stay nil.
        let beforeMenu = HandsObserved.WindowControls(items: ["AXTextArea||body|Document": 1, "AXToolbar|||": 1])
        let afterFindBar = HandsObserved.WindowControls(items: [
            "AXTextArea||body|Document": 1, "AXToolbar|||": 1,
            "AXTextField|AXSearchField||Find": 1, "AXButton|||Replace": 1,
        ])
        let afterMarkupToolbar = HandsObserved.WindowControls(items: [
            "AXTextArea||body|Document": 1, "AXToolbar|||": 2, "AXButton|||Sketch": 1,
        ])
        #expect(HandsObserved.WindowControls.confirmedAppearance(before: beforeMenu, after: afterFindBar) == "display_changed")
        #expect(HandsObserved.WindowControls.confirmedAppearance(before: beforeMenu, after: afterMarkupToolbar) == "display_changed")
        #expect(HandsObserved.WindowControls.confirmedAppearance(before: beforeMenu, after: beforeMenu) == nil)
        #expect(HandsObserved.WindowControls.confirmedAppearance(before: nil, after: afterFindBar) == nil)
        #expect(HandsObserved.WindowControls.confirmedAppearance(before: beforeMenu, after: nil) == nil)
    }

    // MARK: Run 6 regressions — Preview Export menu & Save dismissal confirmation, Finder Icon View inline rename

    @Test func previewExportMenuAndSaveButtonConfirmationDistinguishRealTransitionsFromNoOps() {
        // 1. Menu command (e.g. Preview File > Export…) opening a sheet, dialog, or alert confirms `sheet_opened`.
        #expect(HandsObserved.menuSheetEvidence(
            sheetCountBefore: 0, sheetCountAfter: 1, hasNewSheetElement: true,
            modalCountBefore: 0, modalCountAfter: 1,
            focusedChangedToDialogOrSheet: false, newAlertWindowDetected: false
        ) == "sheet_opened")
        #expect(HandsObserved.menuSheetEvidence(
            sheetCountBefore: 0, sheetCountAfter: 0, hasNewSheetElement: false,
            modalCountBefore: 0, modalCountAfter: 1,
            focusedChangedToDialogOrSheet: false, newAlertWindowDetected: false
        ) == "sheet_opened")
        #expect(HandsObserved.menuSheetEvidence(
            sheetCountBefore: 0, sheetCountAfter: 0, hasNewSheetElement: false,
            modalCountBefore: 0, modalCountAfter: 0,
            focusedChangedToDialogOrSheet: true, newAlertWindowDetected: false
        ) == "sheet_opened")
        #expect(HandsObserved.menuSheetEvidence(
            sheetCountBefore: 0, sheetCountAfter: 0, hasNewSheetElement: false,
            modalCountBefore: 0, modalCountAfter: 0,
            focusedChangedToDialogOrSheet: false, newAlertWindowDetected: true
        ) == "sheet_opened")
        // Genuine no-op menu command stays nil (unconfirmed).
        #expect(HandsObserved.menuSheetEvidence(
            sheetCountBefore: 0, sheetCountAfter: 0, hasNewSheetElement: false,
            modalCountBefore: 0, modalCountAfter: 0,
            focusedChangedToDialogOrSheet: false, newAlertWindowDetected: false
        ) == nil)

        // 2. Pressing Save/Export confirms `window_closed` when sheet dismisses, `sheet_opened` on Replace alert,
        // and stays nil (unconfirmed) on genuine no-op where the sheet stays open.
        #expect(HandsObserved.saveButtonEvidence(isSaveButton: true, openedNestedAlert: false, sheetDismissed: true) == "window_closed")
        #expect(HandsObserved.saveButtonEvidence(isSaveButton: true, openedNestedAlert: true, sheetDismissed: false) == "sheet_opened")
        #expect(HandsObserved.saveButtonEvidence(isSaveButton: true, openedNestedAlert: true, sheetDismissed: true) == "sheet_opened")
        #expect(HandsObserved.saveButtonEvidence(isSaveButton: false, openedNestedAlert: false, sheetDismissed: true) == "window_closed")
        #expect(HandsObserved.saveButtonEvidence(isSaveButton: true, openedNestedAlert: false, sheetDismissed: false) == nil)
        #expect(HandsObserved.saveButtonEvidence(isSaveButton: false, openedNestedAlert: false, sheetDismissed: false) == nil)

        // 3. SavePanel dismissal confirms both destroyed sheets and cached/reused NSSavePanel sheets that
        // detached cleanly from their parent, while rejecting unreadable AX reads and still-attached sheets.
        #expect(HandsMacExecutor.SavePanel.dismissalConfirmed(
            boundWindowAlive: true, parentChildrenReadable: true,
            parentContainsSheet: false, parentSheetsEmpty: true,
            sheetIsGone: true, sheetStillFocused: false, sheetStillInsideParent: false
        ))
        #expect(HandsMacExecutor.SavePanel.dismissalConfirmed(
            boundWindowAlive: true, parentChildrenReadable: true,
            parentContainsSheet: false, parentSheetsEmpty: true,
            sheetIsGone: false, sheetStillFocused: false, sheetStillInsideParent: false
        ))
        // Unreadable parent children or still-attached/focused sheet NEVER falsely confirms dismissal.
        #expect(!HandsMacExecutor.SavePanel.dismissalConfirmed(
            boundWindowAlive: true, parentChildrenReadable: false,
            parentContainsSheet: false, parentSheetsEmpty: true,
            sheetIsGone: true, sheetStillFocused: false, sheetStillInsideParent: false
        ))
        #expect(!HandsMacExecutor.SavePanel.dismissalConfirmed(
            boundWindowAlive: true, parentChildrenReadable: true,
            parentContainsSheet: true, parentSheetsEmpty: false,
            sheetIsGone: false, sheetStillFocused: false, sheetStillInsideParent: false
        ))
        #expect(!HandsMacExecutor.SavePanel.dismissalConfirmed(
            boundWindowAlive: true, parentChildrenReadable: true,
            parentContainsSheet: false, parentSheetsEmpty: true,
            sheetIsGone: false, sheetStillFocused: true, sheetStillInsideParent: false
        ))
        #expect(!HandsMacExecutor.SavePanel.dismissalConfirmed(
            boundWindowAlive: true, parentChildrenReadable: true,
            parentContainsSheet: false, parentSheetsEmpty: true,
            sheetIsGone: false, sheetStillFocused: false, sheetStillInsideParent: true
        ))
        // Failed AXSheets or cached-panel detachment reads NEVER falsely confirm dismissal.
        #expect(!HandsMacExecutor.SavePanel.dismissalConfirmed(
            boundWindowAlive: true, parentChildrenReadable: true,
            parentContainsSheet: false, parentSheetsReadable: false, parentSheetsEmpty: true,
            sheetIsGone: false, sheetDetachmentReadable: true,
            sheetStillFocused: false, sheetStillInsideParent: false
        ))
        #expect(!HandsMacExecutor.SavePanel.dismissalConfirmed(
            boundWindowAlive: true, parentChildrenReadable: true,
            parentContainsSheet: false, parentSheetsReadable: true, parentSheetsEmpty: true,
            sheetIsGone: false, sheetDetachmentReadable: false,
            sheetStillFocused: false, sheetStillInsideParent: false
        ))
    }

    @Test func finderIconViewInlineRenameAcceptsTextAreaBelowIconAndRejectsUnrelatedFields() {
        // 1. Both List View AXTextField and Icon View AXTextArea inline editors are accepted as rename editors.
        #expect(HandsMacExecutor.isFinderRenameEditorRole("AXTextField", role: "textbox"))
        #expect(HandsMacExecutor.isFinderRenameEditorRole("AXTextArea", role: "textbox"))
        #expect(!HandsMacExecutor.isFinderRenameEditorRole("AXTextField", role: "searchbox"))
        #expect(!HandsMacExecutor.isFinderRenameEditorRole("AXStaticText", role: "text"))

        // 2. Geometry: List View row overlap and Icon View label directly below icon thumbnail both match,
        // while toolbar Search field or far-away editors are rejected.
        let iconContainer = CGRect(x: 200, y: 120, width: 600, height: 420)
        let iconThumbnail = CGRect(x: 260, y: 180, width: 64, height: 64)
        let labelBelowIcon = CGRect(x: 242, y: 248, width: 100, height: 22)
        let overlappingRow = CGRect(x: 220, y: 180, width: 420, height: 22)
        let listEditor = CGRect(x: 250, y: 181, width: 180, height: 20)
        let toolbarSearch = CGRect(x: 540, y: 82, width: 200, height: 24)
        let distantOtherIcon = CGRect(x: 560, y: 400, width: 100, height: 22)

        #expect(HandsMacExecutor.finderRenameFrameMatches(editor: listEditor, item: overlappingRow, container: iconContainer))
        #expect(HandsMacExecutor.finderRenameFrameMatches(editor: labelBelowIcon, item: iconThumbnail, container: iconContainer))
        #expect(!HandsMacExecutor.finderRenameFrameMatches(editor: toolbarSearch, item: iconThumbnail, container: iconContainer))
        #expect(!HandsMacExecutor.finderRenameFrameMatches(editor: distantOtherIcon, item: iconThumbnail, container: iconContainer))
        #expect(!HandsMacExecutor.finderRenameFrameMatches(editor: .zero, item: iconThumbnail, container: iconContainer))

        // 3. Lineage: accepts editor inside item/list/window, or detached AXTextArea inside AXScrollArea ->
        // non-document floating window / AXApplication; rejects AXToolbar, AXSheet, and sibling AXStandardWindow.
        #expect(HandsMacExecutor.finderRenameLineageAllowed(insideItemOrListOrWindow: true, ancestorRoles: []))
        #expect(HandsMacExecutor.finderRenameLineageAllowed(
            insideItemOrListOrWindow: false,
            ancestorRoles: [("AXScrollArea", ""), ("AXWindow", ""), ("AXApplication", "")]
        ))
        #expect(HandsMacExecutor.finderRenameLineageAllowed(
            insideItemOrListOrWindow: false,
            ancestorRoles: [("AXApplication", "")]
        ))
        #expect(!HandsMacExecutor.finderRenameLineageAllowed(
            insideItemOrListOrWindow: false,
            ancestorRoles: [("AXToolbar", ""), ("AXWindow", "AXStandardWindow"), ("AXApplication", "")]
        ))
        #expect(!HandsMacExecutor.finderRenameLineageAllowed(
            insideItemOrListOrWindow: false,
            ancestorRoles: [("AXSheet", ""), ("AXWindow", "AXStandardWindow"), ("AXApplication", "")]
        ))
        #expect(!HandsMacExecutor.finderRenameLineageAllowed(
            insideItemOrListOrWindow: false,
            ancestorRoles: [("AXScrollArea", ""), ("AXWindow", "AXStandardWindow"), ("AXApplication", "")]
        ))

        // 4. Value matching accepts full filename, stem-only, leading-space filenames, and trailing newline from Icon View AXTextArea.
        #expect(HandsMacExecutor.finderRenameValueMatches(editorValue: "draft-v1.txt", itemName: "draft-v1.txt"))
        #expect(HandsMacExecutor.finderRenameValueMatches(editorValue: "draft-v1.txt\n", itemName: "draft-v1.txt"))
        #expect(HandsMacExecutor.finderRenameValueMatches(editorValue: "draft-v1", itemName: "draft-v1.txt"))
        #expect(HandsMacExecutor.finderRenameValueMatches(editorValue: " draft.txt", itemName: " draft.txt"))
        #expect(HandsMacExecutor.finderRenameValueMatches(editorValue: " draft.txt\n", itemName: " draft.txt"))
        #expect(!HandsMacExecutor.finderRenameValueMatches(editorValue: "keep-here.txt", itemName: "draft-v1.txt"))
        #expect(!HandsMacExecutor.finderRenameValueMatches(editorValue: "   \n", itemName: "draft-v1.txt"))
    }
}
