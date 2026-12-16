import AppKit
import Testing
@testable import FoveoKit

/// Safety and data integrity on the Mac: shortcut chords that send or delete ask first in any modifier order,
/// expect.value needs a field to read, a wait or check counts a label and its field as there, a transparent
/// helper layer never disowns a menu, and every confirmed step says what it saw. Everything here is silent:
/// no window, no pointer, no capture. The same paths on real windows (a form whose script resets a field, a
/// menu over a transparent layer, a selected heading, a canvas) run in the lab host
/// (`HandsTests.macHandsSafetyOnARealWindow`, on CI or with FOVEO_VISIBLE_TESTS=1).
@MainActor
struct HandsSafetyTests {
    init() { Outside.makeInert() }

    // MARK: Shortcut chords (#5)

    @Test func submitChordsAskFirstInAnyModifierOrder() {
        let chords = ["Meta+Backspace", "Meta+Delete", "Alt+Meta+Backspace", "Meta+Alt+Backspace", "Shift+Meta+Backspace",
                      "Shift+Meta+Delete", "Meta+Enter", "Control+Enter", "Shift+Meta+Enter", "Meta+Shift+D", "Shift+Meta+d",
                      "Meta+D", "Meta+q", "Meta+Q"]
        for key in chords {
            #expect(HandsRules.ruleTier(["do": "key", "key": key], policy: [:], surface: "mac") == "submit", "\(key)")
            #expect(HandsRules.ruleTier(["do": "key", "key": key], policy: [:], surface: "browser") == "submit", "\(key)")
        }
        // Copy, a plain letter, Tab and a Meta+d bookmark are not; bare Enter on the Mac waits for focus.
        for key in ["Meta+c", "d", "D", "Shift+Tab", "Meta+d", "Alt+Backspace"] {
            #expect(HandsRules.ruleTier(["do": "key", "key": key], policy: [:], surface: "mac") != "submit", "\(key)")
        }
        #expect(HandsRules.chord("Shift+Meta+d") == HandsRules.chord("Meta+Shift+D"))
        #expect(HandsRules.chord("Meta+D") == "Shift+Meta+d")
    }

    // MARK: expect.value needs a field (#26)

    @Test func expectValueWithoutAFieldIsRefused() throws {
        let noField: [JSONObject] = [["do": "key", "key": "Tab", "expect": ["value": "hello"]],
                                     ["do": "scroll", "by": "page_down", "expect": ["value": "hello"]]]
        for step in noField {
            do {
                _ = try HandsValidator.object("RunInput", ["intent": "Check", "steps": [step]])
                Issue.record("accepted \(step)")
            } catch let failure as HandsValidator.Failure {
                #expect("\(failure)".contains("expect.value needs a target"), "\(failure)")
            }
        }
        // The step's own target, or a target named in the expect, is a field to read.
        _ = try HandsValidator.object("RunInput", ["intent": "Check", "steps": [
            ["do": "fill", "target": ["role": "textbox", "name": "Title"], "text": "hello", "expect": ["value": "hello"]],
            ["do": "key", "key": "Tab", "expect": ["value": "hello", "target": ["role": "textbox", "name": "Title"]]],
        ]])
    }

    // MARK: Presence (#9)

    private func node(_ axRole: String, _ name: String, value: String? = nil) -> HandsNode {
        HandsNode(element: AXUIElementCreateApplication(94_100), axRole: axRole, subrole: "", role: HandsAX.role(axRole, ""), name: name,
                  value: value, enabled: true, focused: false, frame: CGRect(x: 0, y: 0, width: 10, height: 10), identifier: "",
                  children: [], titleElement: nil)
    }

    @Test func aLabelAndItsFieldAreThereNotAmbiguous() throws {
        let form = [node("AXStaticText", "Customer name:"), node("AXTextField", "Customer name"), node("AXButton", "Save")]
        let text = try #require(HandsMacExecutor.presence(["text": "customer  name"]))
        #expect(form.filter(text).count == 2)
        let field = try #require(HandsMacExecutor.presence(["role": "textbox", "name": "Customer\u{200E} Name"]))
        #expect(form.filter(field).count == 1)
        // A value reads as text too: a field showing "Draft saved" is there for {text}.
        let saved = try #require(HandsMacExecutor.presence(["text": "Draft saved"]))
        #expect([node("AXTextField", "Status", value: "Draft saved")].filter(saved).count == 1)
        #expect(HandsMacExecutor.presence(["text": "  "]) == nil)
        #expect(HandsMacExecutor.presence(["role": "button", "name": ""]) == nil)
    }

    // MARK: Menus over a transparent layer (#25)

    private func row(_ id: Int, pid: Int, layer: Int = 0, alpha: Double = 1, bounds: CGRect) -> [String: Any] {
        [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer,
         kCGWindowAlpha as String: alpha, kCGWindowBounds as String: bounds.dictionaryRepresentation]
    }

    @Test func aTransparentHelperLayerNeverDisownsAMenu() {
        let board = CGRect(x: 100, y: 100, width: 900, height: 700)
        // Front to back: Freeform's transparent full-screen helper, then the board window.
        let rows = [row(30, pid: 500, alpha: 0, bounds: CGRect(x: 0, y: 0, width: 1800, height: 1100)),
                    row(31, pid: 500, bounds: board),
                    row(32, pid: 501, bounds: CGRect(x: 1200, y: 100, width: 400, height: 400)),
                    row(33, pid: 500, layer: Int(CGWindowLevelForKey(.popUpMenuWindow)), bounds: CGRect(x: 300, y: 300, width: 200, height: 260))]
        let windows = HandsMacExecutor.menuWindows(rows, pid: 500)
        #expect(windows.map(\.id) == [31])
        let menu = CGRect(x: 300, y: 300, width: 200, height: 260)
        #expect(HandsMacExecutor.menuBelongs(menu, to: [31], windows: windows))
        // Counting the helper as a window would have said the menu was over someone else's window.
        let unfiltered: [(id: CGWindowID, bounds: CGRect)] = [(30, CGRect(x: 0, y: 0, width: 1800, height: 1100)), (31, board)]
        #expect(!HandsMacExecutor.menuBelongs(menu, to: [31], windows: unfiltered))
        // A capture of the window takes in the menu that opened over it, and only that app's.
        #expect(HandsShot.menuWindows(rows, pid: 500, area: board, menus: [menu]) == [33])
        #expect(HandsShot.menuWindows(rows, pid: 501, area: board, menus: [menu]).isEmpty)
        #expect(HandsShot.menuWindows(rows, pid: 500, area: CGRect(x: 1500, y: 900, width: 50, height: 50), menus: [menu]).isEmpty)
        // A popup of the same app that is not one of the window's menus (another document's) stays out.
        #expect(HandsShot.menuWindows(rows, pid: 500, area: board, menus: []).isEmpty)
        #expect(HandsShot.menuWindows(rows, pid: 500, area: board, menus: [CGRect(x: 600, y: 500, width: 100, height: 80)]).isEmpty)
    }

    // MARK: Evidence (#10, #24)

    @Test func everyConfirmedStepSaysWhatItSaw() {
        let still = HandsObserved(focus: "AXTextField||title|Title", value: "5:hello:hello", title: "Board", sheets: 0, windows: 1)
        #expect(HandsObserved.evidence(before: still, after: still) == nil)
        var typed = still
        typed.value = "6:hello!:hello!"
        #expect(HandsObserved.evidence(before: still, after: typed) == "value_changed")
        var sheet = still
        sheet.sheets = 1
        #expect(HandsObserved.evidence(before: still, after: sheet) == "sheet_opened")
        var window = still
        window.windows = 2
        #expect(HandsObserved.evidence(before: still, after: window) == "window_opened")
        var titled = still
        titled.title = "Board 2"
        #expect(HandsObserved.evidence(before: still, after: titled) == "title_changed")
        var moved = still
        moved.focus = "AXButton||save|Save"
        #expect(HandsObserved.evidence(before: still, after: moved) == "focus_changed")
        var closed = still
        closed.sheets = 0
        sheet.sheets = 1
        #expect(HandsObserved.evidence(before: sheet, after: closed) == "element_gone")
        #expect(HandsObserved.effect(before: still, after: typed) == "confirmed")
        #expect(HandsObserved.effect(before: still, after: still) == "sent")
    }

    @Test func aPointerGestureIsConfirmedOnlyByWhatItHitOrDrew() {
        let still = HandsObserved(focus: "AXGroup||canvas|Board", value: "", title: "Board", sheets: 0, windows: 1)
        var focusMoved = still
        focusMoved.focus = "AXWindow||board|Board"
        var titled = still
        titled.title = "Board (edited)"
        // Focus or the title moving because Foveo brought the app forward is no proof a stroke drew anything.
        #expect(HandsObserved.pointerEvidence(before: still, after: focusMoved, hitBefore: nil, hitAfter: nil, createdInPath: false) == nil)
        #expect(HandsObserved.pointerEvidence(before: still, after: titled, hitBefore: nil, hitAfter: nil, createdInPath: false) == nil)
        // The control it hit changed, or a shape appeared in the path: confirmed, and which.
        let off = HandsObserved.HitState(readable: true, value: nil, checked: false)
        let on = HandsObserved.HitState(readable: true, value: nil, checked: true)
        #expect(HandsObserved.pointerEvidence(before: still, after: still, hitBefore: off, hitAfter: on, createdInPath: false) == "checked_changed")
        let low = HandsObserved.HitState(readable: true, value: "20", checked: nil)
        let high = HandsObserved.HitState(readable: true, value: "80", checked: nil)
        #expect(HandsObserved.pointerEvidence(before: still, after: still, hitBefore: low, hitAfter: high, createdInPath: false) == "value_changed")
        #expect(HandsObserved.pointerEvidence(before: still, after: still, hitBefore: nil, hitAfter: nil, createdInPath: true) == "element_created_in_path")
        var dialog = still
        dialog.sheets = 1
        #expect(HandsObserved.pointerEvidence(before: still, after: dialog, hitBefore: nil, hitAfter: nil, createdInPath: false) == "sheet_opened")
        // A hit that could not be read either time says nothing.
        #expect(HandsObserved.pointerEvidence(before: still, after: still, hitBefore: HandsObserved.HitState(), hitAfter: on, createdInPath: false) == nil)
    }

    // MARK: Keys that take text away (#4)

    @Test func aKeyThatShrinksTextItWasNotMeantToRemoveIsCaught() {
        var before = HandsObserved(focus: "AXTextArea||doc|Notes", value: "x", title: "Notes", sheets: 0, windows: 1)
        before.valueCount = 120
        var after = before
        after.valueCount = 101
        // Enter typed over a selected heading: text went away, and Enter is no delete.
        #expect(HandsObserved.removedText(before: before, after: after, key: "Enter"))
        #expect(HandsObserved.removedText(before: before, after: after, key: "a"))
        // Backspace, cut and undo are meant to.
        for key in ["Backspace", "Meta+Backspace", "Delete", "Meta+x", "Meta+z"] {
            #expect(!HandsObserved.removedText(before: before, after: after, key: key), "\(key)")
        }
        // A composer that empties once it sends is not text taken away; nor is focus that moved.
        after.valueCount = 0
        #expect(!HandsObserved.removedText(before: before, after: after, key: "Enter"))
        after.valueCount = 101
        after.focus = "AXTextField||title|Title"
        #expect(!HandsObserved.removedText(before: before, after: after, key: "Enter"))

        #expect(HandsKeys.replacesSelection("Enter") && HandsKeys.replacesSelection("a") && HandsKeys.replacesSelection("Space"))
        #expect(!HandsKeys.replacesSelection("Meta+c") && !HandsKeys.replacesSelection("ArrowDown") && !HandsKeys.replacesSelection("Tab"))
        #expect(HandsKeys.selects("Meta+a") && HandsKeys.selects("Shift+ArrowRight") && !HandsKeys.selects("ArrowRight"))
    }

    // MARK: Tab strips (#6)

    @Test func aLongTabStripFoldsToOneLine() {
        #expect(!HandsMacExecutor.foldsTabs(count: 6, browser: true))
        #expect(HandsMacExecutor.foldsTabs(count: 7, browser: true))
        #expect(!HandsMacExecutor.foldsTabs(count: 20, browser: false))
        #expect(HandsMacExecutor.foldsTabs(count: 21, browser: false))
    }

    // MARK: Normalized text

    @Test func aFillReadsBackEveryCharacter() {
        #expect(HandsText.exact("first\n", "first\n"))
        #expect(HandsText.exact("a\u{200E}b\r\nc", "ab\nc"))
        // A field that dropped a trailing line break or a space did not take what was asked.
        #expect(!HandsText.exact("first", "first\n"))
        #expect(!HandsText.exact("two  spaces", "two spaces"))
        #expect(!HandsText.exact(nil, ""))
    }

    @Test func textIsComparedTheWayAPersonReadsIt() {
        #expect(HandsText.same("  Hello\u{200E}   world ", "Hello world"))
        #expect(HandsText.same("Line one\nLine two", "Line one\nLine two"))
        #expect(!HandsText.same("Line one Line two", "Line one\nLine two"))
        #expect(!HandsText.same("", "x"))
        #expect(HandsText.key("Customer\u{00A0}Name") == "customer name")
    }
}
