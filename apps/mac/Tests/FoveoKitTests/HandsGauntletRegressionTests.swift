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
        let dirty = HandsObserved.DocumentSaveState(edited: true, title: "order-draft.txt", editedBadge: false, documentMtime: 100)
        let clean = HandsObserved.DocumentSaveState(edited: false, title: "order-draft.txt", editedBadge: false, documentMtime: 100)
        #expect(HandsObserved.DocumentSaveState.confirmedSave(before: dirty, after: clean) == "title_changed")

        // Titlebar "Edited" badge clearing confirms Save.
        let badgeBefore = HandsObserved.DocumentSaveState(edited: nil, title: "order-draft.txt — Edited", editedBadge: true, documentMtime: nil)
        let badgeAfter = HandsObserved.DocumentSaveState(edited: nil, title: "order-draft.txt", editedBadge: false, documentMtime: nil)
        #expect(HandsObserved.DocumentSaveState.confirmedSave(before: badgeBefore, after: badgeAfter) == "title_changed")

        // Advancing AXDocument mtime confirms Save.
        let oldDisk = HandsObserved.DocumentSaveState(edited: false, title: "order-draft.txt", editedBadge: false, documentMtime: 1000)
        let newDisk = HandsObserved.DocumentSaveState(edited: false, title: "order-draft.txt", editedBadge: false, documentMtime: 1001.5)
        #expect(HandsObserved.DocumentSaveState.confirmedSave(before: oldDisk, after: newDisk) == "title_changed")

        // Unreadable post-save badge state (nil) NEVER falsely confirms a cleared badge.
        let unreadableAfter = HandsObserved.DocumentSaveState(edited: nil, title: nil, editedBadge: nil, documentMtime: nil)
        #expect(HandsObserved.DocumentSaveState.confirmedSave(before: badgeBefore, after: unreadableAfter) == nil)

        // Genuine no-op (already clean, no title change, no disk mtime change) stays nil (unconfirmed).
        let synthetic = HandsObserved.DocumentSaveState(edited: false, title: "Document A", editedBadge: false, documentMtime: nil)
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
    }
}
