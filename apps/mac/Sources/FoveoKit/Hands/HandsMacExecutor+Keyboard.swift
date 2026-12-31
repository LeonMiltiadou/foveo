import AppKit
import ApplicationServices

extension HandsMacExecutor {
    /// Keep the actual AX objects across dwell, an approval and a pause. Another field can
    /// have exactly the same name, role and value, even within the same document.
    struct KeyboardDestination {
        let focused: AXUIElement
        let target: AXUIElement
        let range: String?
        var row: AXUIElement?
        var item: FinderItem?
        var panelShortcut: (input: Int64, pauses: Int64, folder: String?)?
    }

    func owns(_ element: AXUIElement, in bound: Bound) -> Bool {
        if let panel = bound.panel { return CFEqual(element, panel.field) && panel.current(bound) }
        if let attached = bound.attachedSheet { return attached.owns(element, in: bound) }
        if let match = isFinderEditor(element, in: bound) { return match }
        guard HandsAX.windowID(bound.window) == bound.id else { return false }
        if HandsAX.belongs(element, to: bound.window) { return true }
        return HandsWindows.ownsFocusElement(element, in: bound, allowUnobservedSheets: false, alreadyCheckedBound: true)
    }

    /// Only used to corroborate a transiently unreadable toolbar editor.
    /// No text or selections leave this dispatch.
    struct ToolbarEdit {
        let before: String
        let range: CFRange
        let text: String
        let stamp: Int64
        let pauses: Int64
        var written = 0

        func matches(_ element: AXUIElement) -> Bool {
            let prefix = String(decoding: text.utf16.prefix(written), as: UTF16.self)
            let expected = (before as NSString).replacingCharacters(
                in: NSRange(location: range.location, length: range.length), with: prefix)
            guard let actual = HandsMacExecutor.readBack(element), actual.utf8.elementsEqual(expected.utf8),
                  let caret = HandsMacExecutor.selectionRange(element) else { return false }
            return caret.location == range.location + written && caret.length == 0
        }
    }

    /// Check the exact editor again at each dispatch, including every fallback chunk.
    func inputBlocker(_ element: AXUIElement, _ bound: Bound, escape: Bool = false,
                              partial: Bool = false, toolbar: ToolbarEdit? = nil) -> Outcome? {
        func stopped(_ failure: Outcome) -> Outcome {
            guard partial else { return failure }
            var result = failure
            result.detail = (failure.detail ?? "") + " Check for a partial edit before continuing."
            result.effect = "sent"
            result.verification = "dispatch_only"
            return result
        }
        // An AX request can itself take 250 ms to time out. Start the
        // observation budget only once we know a fresh read is needed.
        var observationEnd: TimeInterval?
        repeat {
            let node = HandsAX.node(element)
            let focus = keyboardFocus(bound)
            let ready = node?.secure == false && node?.refuses == false &&
                focus.map { CFEqual(element, $0) } == true && !HandsGuard.secureInputOn
            // A notification can arrive between characters. On uncertainty,
            // consult the direct menu list too, even before the notification.
            if !escape, let menu = keyboardMenu(bound, observedOnly: ready && observationEnd == nil) {
                // Safari can publish a toolbar scroll area before its list.
                // Wait only inside this edit (or before dispatch), with no input,
                // until the same surface is positively passive or has been destroyed.
                guard observationEnd == nil, ready, (!partial || toolbar != nil), let surface = menu.updatingAddress else { return stopped(menu) }
                let waitStamp = toolbar?.stamp ?? gate.inputStamp
                let waitPauses = toolbar?.pauses ?? gate.observe().pauses
                let end = ProcessInfo.processInfo.systemUptime + (partial ? 0.15 : 0.25)
                observationEnd = end
                repeat {
                    guard gate.isRunning, !gate.recentInput, gate.inputStamp == waitStamp,
                          gate.observe().pauses == waitPauses, !HandsGuard.secureInputOn,
                          keyboardFocus(bound).map({ CFEqual($0, element) }) == true,
                          ProcessInfo.processInfo.systemUptime < end else { return stopped(menu) }
                    Thread.sleep(forTimeInterval: 0.025)
                    if HandsAX.isGone(surface) { break }
                    let state = menuWatch.addressSuggestions(surface, pid: bound.pid)
                    if state == .blocking { return stopped(menu) }
                    if state == .passive { break }
                } while true
                // Recheck the full menu list, focus, exact text and caret.
                continue
            }
            guard gate.isRunning else { return stopped(focusFailure(bound)) }
            if let toolbar, gate.inputStamp != toolbar.stamp || gate.observe().pauses != toolbar.pauses || gate.recentInput {
                return stopped(focusFailure(bound, "Input changed during the address edit."))
            }
            if ready {
                if observationEnd != nil, let toolbar {
                    guard let node, node.focused, Self.browserToolbar(node, bundle: bound.bundle), toolbar.matches(element),
                          keyboardFocus(bound).map({ CFEqual($0, element) }) == true, !HandsGuard.secureInputOn else {
                        return stopped(focusFailure(bound, "The address or caret could not be verified."))
                    }
                    if let menu = keyboardMenu(bound) { return stopped(menu) }
                    guard gate.isRunning, !gate.recentInput, gate.inputStamp == toolbar.stamp, gate.observe().pauses == toolbar.pauses else {
                        return stopped(focusFailure(bound, "Input changed during the address edit."))
                    }
                }
                return nil
            }
            // A missing AX reply during a toolbar update is not evidence
            // of a different owner. Never wait through an observed change,
            // a disabled field, a menu, or an interruption. No key is replayed.
            guard partial, toolbar != nil, node?.secure != true, node?.refuses != true,
                  focus.map({ CFEqual($0, element) }) ?? true, !HandsGuard.secureInputOn else {
                let issue = focus.map { CFEqual($0, element) ? "The field is unavailable." : "A different editor has focus." }
                    ?? "Keyboard ownership is unreadable."
                return stopped(focusFailure(bound, issue))
            }
            guard keyboardWindow(bound) else {
                return stopped(focusFailure(bound, "The address window could not be verified."))
            }
            guard let owner = HandsAX.focusedElement(pid: bound.pid) else {
                return stopped(focusFailure(bound, "The focused editor is unreadable."))
            }
            guard CFEqual(owner, element) else {
                return stopped(focusFailure(bound, "A different editor has focus."))
            }
            let now = ProcessInfo.processInfo.systemUptime
            let end = observationEnd ?? (now + 0.15)
            guard now < end else {
                return stopped(focusFailure(bound, "The address field did not settle."))
            }
            observationEnd = end
            Thread.sleep(forTimeInterval: 0.025)
        } while true
    }

    func readyForInput(_ element: AXUIElement, _ bound: Bound) -> Bool {
        inputBlocker(element, bound) == nil
    }

    /// Inside a web page: an AXWebArea above it.
    static func inWebArea(_ element: AXUIElement) -> Bool { webArea(of: element) != nil }

    static func webArea(of element: AXUIElement) -> AXUIElement? {
        var current = HandsAX.parent(element)
        for _ in 0..<40 {
            guard let here = current else { return nil }
            if HandsAX.string(here, kAXRoleAttribute) == "AXWebArea" { return here }
            current = HandsAX.parent(here)
        }
        return nil
    }

    /// A browser's own text field (its address or search bar), outside any page.
    static func browserChrome(_ node: HandsNode, bundle: String) -> Bool {
        webBrowsers.contains(bundle) && ["textbox", "searchbox", "combobox"].contains(node.role) && !inWebArea(node.element)
    }

    /// Only browser-owned fields in a native toolbar. A sheet or a toolbar
    /// inside a page must keep its own input and approval rules.
    static func browserToolbar(_ node: HandsNode, bundle: String) -> Bool {
        guard browserChrome(node, bundle: bundle) else { return false }
        var parent = HandsAX.parent(node.element)
        for _ in 0..<12 {
            guard let next = parent, let role = HandsAX.string(next, kAXRoleAttribute) else { break }
            if role == "AXToolbar" { return true }
            if ["AXWebArea", "AXSheet", "AXWindow"].contains(role) { break }
            parent = HandsAX.parent(next)
        }
        return false
    }

    /// A successful editor read is local to that editor. Finder may keep showing a
    /// provisional name indefinitely, or discard it on Escape.
    func editorResult(_ result: Outcome, field: HandsNode, in bound: Bound) -> Outcome {
        guard result.effect == "confirmed", result.evidence == "value_changed",
              ["textbox", "searchbox", "combobox"].contains(field.role) || bound.bundle == "com.apple.finder" else { return result }
        var edit = result
        edit.verification = "editor_only"
        let standardFinderWindow = bound.bundle == "com.apple.finder" && bound.panel == nil && bound.attachedSheet == nil
            && HandsAX.string(bound.window, kAXRoleAttribute) == "AXWindow"
            && HandsAX.string(bound.window, kAXSubroleAttribute) == "AXStandardWindow"
        if standardFinderWindow, field.role != "searchbox" {
            edit.effect = "unverified"
            edit.evidence = nil
        }
        return edit
    }

    struct PlanKeyboard {
        /// Where the plan last left keyboard focus (fill, type, focus, key), and a selection it made itself.
        var focusIntent: AXUIElement?
        var destinations = [Int: KeyboardDestination]()
        var calculations = [Int: (input: String, display: [String])]()
        var waitingForEditor = false
        var returnRow: AXUIElement?
        var finderSelection: FinderItem?
        var planSelection: SelectionMark?
    }

    /// Revalidate the exact destination across pauses, including selections
    /// and Save panel shortcuts. No input is dispatched here.
    func prepareKeyboard(_ step: JSONObject, index n: Int, node: HandsNode?, in bound: Bound,
                         keyboard: inout PlanKeyboard, tapOn: Bool, initialInput: Int64, initialPauses: Int64) -> Outcome? {
        let verb = step.string("do")
        if let input = HandsCalculator.input(step, in: bound) {
            guard keyboard.focusIntent == nil, let pad = initialKeypad(bound) else {
                return focusFailure(bound, "Check the Calculator window and its keypad before continuing.")
            }
            // Reject an unsupported suffix before the first press.
            guard (1...32).contains(input.utf8.count), Set(input).allSatisfy({ pad.button($0, in: bound) != nil }) else {
                return Outcome(status: "failed", stop: "not_supported",
                               detail: "Use up to 32 digits or operations with matching Calculator buttons. Nothing was entered.")
            }
            if let previous = keyboard.calculations[n], previous.display != pad.display {
                return Outcome(status: "failed", stop: "target_changed")
            }
            keyboard.calculations[n] = (input, pad.display)
            return nil
        }
        guard let focused = keyboardFocus(bound, matching: node == nil || verb == "menu" ? keyboard.focusIntent : nil,
                                          afterReturn: keyboard.waitingForEditor && gate.observe().pauses == initialPauses ? keyboard.returnRow : nil) else {
            if step.string("key") != "Escape", let menu = keyboardMenu(bound) { return menu }
            return focusFailure(bound, "The keyboard destination changed before the step. Check which field is active.")
        }
        if verb == "menu", let node {
            guard let editor = HandsAX.node(focused), !editor.secure, !HandsGuard.secureInputOn else {
                return Outcome(status: "not_run", stop: "secure_field")
            }
            let range = Self.selectedRange(focused)
            if let previous = keyboard.destinations[n] {
                guard CFEqual(previous.focused, focused), previous.range == range else { return focusFailure(bound) }
                guard CFEqual(previous.target, node.element) else { return Outcome(status: "failed", stop: "target_changed") }
            } else {
                keyboard.destinations[n] = KeyboardDestination(focused: focused, target: node.element, range: range)
            }
            return nil
        }
        let target = node?.element ?? focused
        guard owns(target, in: bound) else { return focusFailure(bound) }
        if HandsAX.node(target)?.secure == true { return Outcome(status: "not_run", stop: "secure_field") }
        let selectAll = HandsKeys.selects(step.string("key")) && HandsKeys.split(step.string("key")).base.lowercased() == "a"
        if (selectAll && keyboard.waitingForEditor) || (verb == "type" && keyboard.returnRow != nil)
            || ((selectAll || verb == "type") && bound.bundle == "com.apple.finder") {
            guard let role = HandsAX.node(target)?.role, ["textbox", "searchbox", "combobox"].contains(role) else {
                return focusFailure(bound, "The editor is not ready. Check the focused field before selecting or typing.")
            }
        }
        if let blocked = selectionGuard(step, element: target, selection: keyboard.planSelection) {
            return Outcome(status: "failed", stop: blocked.reason, detail: blocked.detail)
        }
        let range = Self.selectedRange(target)
        let key = step.string("key")
        let duplicate = bound.bundle == "com.apple.finder" && HandsRules.chord(key) == HandsRules.chord("Meta+d")
        let finderSelectionNow = (key == "Enter" || duplicate) && bound.bundle == "com.apple.finder"
            ? Self.finderSelectedItem(from: target, in: bound) : nil
        let row = finderSelectionNow?.item ?? (key == "Enter" || duplicate ? Self.selectedRow(target) : nil)
        var item: FinderItem?
        if duplicate || (key == "Enter" && bound.bundle == "com.apple.finder" && HandsAX.node(target)?.role != "textbox") {
            guard let row, let selected = keyboard.finderSelection ?? FinderItem.read(row, in: bound),
                  selected.selected(in: bound), Self.finderSameItem(selected.row, row),
                  CFEqual(selected.list, target) || finderSelectionNow.map({ CFEqual(selected.list, $0.list) }) == true else {
                return focusFailure(bound, "Select exactly one Finder item and check its name before continuing.")
            }
            item = selected
        }
        if let previous = keyboard.destinations[n] {
            guard previous.row == row else { return focusFailure(bound, "The selected item changed before Return.") }
            guard CFEqual(previous.focused, focused), CFEqual(previous.target, target), previous.range == range else {
                return focusFailure(bound, "The field or selection changed while the step was waiting.")
            }
        } else {
            var destination = KeyboardDestination(focused: focused, target: target, range: range, row: row, item: item)
            let targetNode = HandsAX.node(target)
            if shouldRouteKeyViaHID(key, bound: bound, field: targetNode) {
                let windowReady: Bool
                if let panel = bound.panel {
                    windowReady = HandsAX.focusedWindow(pid: bound.pid).map({ CFEqual($0, panel.location ?? panel.sheet) }) == true
                } else if let attached = bound.attachedSheet {
                    windowReady = attached.current(bound)
                } else {
                    windowReady = HandsAX.focusedWindow(pid: bound.pid).map({ CFEqual($0, bound.window) || HandsAX.windowID($0) == bound.id }) == true
                }
                guard tapOn, windowReady else {
                    return focusFailure(bound, "Check the active Save panel or Go to Folder window before navigating.")
                }
                var folder: String?
                if let panel = bound.panel, panel.location != nil {
                    let path = Self.readBack(panel.field)
                    if ["Enter", "Return"].contains(HandsKeys.split(key).base) {
                        guard let path, !path.isEmpty else {
                            return focusFailure(bound, "Check the path in Go to Folder before pressing Return.")
                        }
                    }
                    folder = path
                } else if bound.panel == nil,
                          ["Enter", "Return"].contains(HandsKeys.split(key).base),
                          let targetNode, ["textbox", "combobox", "searchbox"].contains(targetNode.role) {
                    folder = Self.readBack(target)
                }
                destination.panelShortcut = (initialInput, initialPauses, folder)
            }
            keyboard.destinations[n] = destination
        }
        return nil
    }

    /// Pure decision rule for whether a step should capture `keyboard.planSelection` on the
    /// settled focused field (select-all, Shift-selection, browser `Meta+l`/`Meta+f`, or browser
    /// toolbar `focus`).
    static func shouldTrackSelection(verb: String, key: String, inBrowser: Bool, isBrowserToolbarFocus: Bool) -> Bool {
        switch verb {
        case "key":
            return HandsKeys.selects(key, inBrowser: inBrowser)
        case "focus":
            return inBrowser && isBrowserToolbarFocus
        case "select_text":
            return true
        default:
            return false
        }
    }

    func recordKeyboard(_ step: JSONObject, index n: Int, node: HandsNode?, in current: Bound,
                        outcome: Outcome, keyboard: inout PlanKeyboard) {
        let verb = step.string("do")
        let inBrowser = Self.webBrowsers.contains(current.bundle) || isChromium(current.pid)
        if !["wait", "assert", "scroll", "hover"].contains(verb) { keyboard.waitingForEditor = false; keyboard.returnRow = nil }
        switch verb {
        case "press" where current.bundle == "com.apple.finder":
            keyboard.finderSelection = node.flatMap { FinderItem.read($0.element, in: current) }
            keyboard.focusIntent = nil
            keyboard.planSelection = nil
        case "press":
            // Preserve focus intent when pressing a toolbar/popover control moves focus into an
            // owned inline child editor or popover (for example Numbers' formula box / Chart picker).
            keyboard.focusIntent = outcome.focus
            keyboard.planSelection = nil
        case "fill", "type":
            if let element = outcome.focus ?? node?.element {
                keyboard.focusIntent = element
            }
            keyboard.planSelection = nil
        case "focus":
            if let element = outcome.focus ?? node?.element {
                keyboard.focusIntent = element
                keyboard.planSelection = Self.onOwner(current.pid) {
                    guard let now = keyboardFocus(current), CFEqual(now, element),
                          let focusedNode = HandsAX.node(now),
                          Self.shouldTrackSelection(
                              verb: "focus", key: "", inBrowser: inBrowser,
                              isBrowserToolbarFocus: Self.browserToolbar(focusedNode, bundle: current.bundle)
                          ) else { return nil }
                    return SelectionMark.read(now)
                }
            } else {
                keyboard.planSelection = nil
            }
        case "key":
            let key = step.string("key")
            keyboard.focusIntent = outcome.focus
            keyboard.waitingForEditor = HandsKeys.split(key).base == "Enter"
            keyboard.returnRow = keyboard.destinations[n]?.row
            if Self.shouldTrackSelection(verb: "key", key: key, inBrowser: inBrowser, isBrowserToolbarFocus: false) {
                keyboard.planSelection = Self.onOwner(current.pid) {
                    guard let expected = outcome.focus, let now = keyboardFocus(current), CFEqual(now, expected) else { return nil }
                    return SelectionMark.read(now)
                }
            } else if HandsKeys.replacesSelection(key) || HandsKeys.types(key) {
                keyboard.planSelection = nil
            }
        case "select_text":
            // The plan made this selection: a key right after it may replace it.
            if let element = node?.element {
                keyboard.focusIntent = element
                keyboard.planSelection = Self.onOwner(current.pid) { SelectionMark.read(element) }
            }
        case "menu":
            keyboard.focusIntent = outcome.focus
            keyboard.planSelection = nil
        case "wait", "assert", "scroll", "hover": break
        default:
            keyboard.focusIntent = nil
            keyboard.planSelection = nil
        }
    }
}
