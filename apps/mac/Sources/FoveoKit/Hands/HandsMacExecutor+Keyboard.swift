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
        if let match = isFinderEditor(element, in: bound) { return match }
        return HandsAX.windowID(bound.window) == bound.id && HandsAX.belongs(element, to: bound.window)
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
                // Wait only inside this edit, with no input, until the same
                // surface is positively passive or has been destroyed.
                guard observationEnd == nil, partial, ready, let toolbar, let surface = menu.updatingAddress else { return stopped(menu) }
                let end = ProcessInfo.processInfo.systemUptime + 0.15
                observationEnd = end
                repeat {
                    guard gate.isRunning, !gate.recentInput, gate.inputStamp == toolbar.stamp,
                          gate.observe().pauses == toolbar.pauses, !HandsGuard.secureInputOn,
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
        if bound.bundle == "com.apple.finder", field.role != "searchbox" {
            edit.effect = "unverified"
            edit.evidence = nil
        }
        return edit
    }
}
