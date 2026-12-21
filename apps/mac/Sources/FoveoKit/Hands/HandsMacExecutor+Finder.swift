import AppKit
import ApplicationServices

extension HandsMacExecutor {
    /// A Finder shortcut acts on the selection, even if a different item
    /// was named in an earlier step. Pin the row and its visible name together.
    struct FinderItem {
        let list: AXUIElement
        let row: AXUIElement
        let label: AXUIElement
        let name: String

        static func read(_ element: AXUIElement, in bound: Bound) -> FinderItem? {
            guard bound.bundle == "com.apple.finder", HandsAX.belongs(element, to: bound.window) else { return nil }
            var row: AXUIElement?
            var parent: AXUIElement? = element
            for _ in 0..<12 {
                guard let here = parent, let role = HandsAX.string(here, kAXRoleAttribute) else { break }
                if role == "AXRow" { row = here }
                if ["AXTable", "AXOutline", "AXList"].contains(role), let row {
                    var label: HandsNode?
                    HandsAX.walk(row, budget: 0.1, maxNodes: 80) { node, _, _ in
                        if label == nil, !node.secure, ["AXTextField", "AXStaticText"].contains(node.axRole),
                           !(node.valueText ?? node.name).isEmpty { label = node }
                        return label == nil
                    }
                    guard let label, let name = label.valueText ?? (label.name.isEmpty ? nil : label.name) else { return nil }
                    return FinderItem(list: here, row: row, label: label.element, name: name)
                }
                parent = HandsAX.parent(here)
            }
            return nil
        }

        func selected(in bound: Bound) -> Bool {
            guard HandsAX.belongs(list, to: bound.window), HandsMacExecutor.selectedRow(list) == row,
                  HandsAX.isInside(label, row), let current = HandsAX.node(label), !current.secure else { return false }
            return (current.valueText ?? current.name) == name
        }
    }

    /// Finder can attach its temporary name editor directly to AXApplication.
    /// Only bind it in response to our Return on one verified item. The field
    /// must overlap that row and initially contain exactly its visible name.
    struct FinderEditor {
        let item: FinderItem
        let field: AXUIElement
        let keyWindow: AXUIElement?

        // The temporary editor can be Finder's key window, or leave AXFocusedWindow
        // empty. The main window must still be the original list. Never let a
        // different document, a dialog or a replacement editor inherit this binding.
        private func ownerMatches(_ bound: Bound) -> Bool {
            let active = HandsAX.focusedWindow(pid: bound.pid)
            guard active == keyWindow else { return false }
            if let active, CFEqual(active, bound.window) { return true }
            let app = AXUIElementCreateApplication(bound.pid)
            HandsAX.setTimeout(app)
            guard let main = HandsAX.related(app, kAXMainWindowAttribute), CFEqual(main, bound.window) else { return false }
            guard let active else { return true }
            if CFEqual(active, field) { return true }
            guard let role = HandsAX.string(active, kAXRoleAttribute), role == "AXWindow",
                  !HandsWindows.documentSubroles.contains(HandsAX.string(active, kAXSubroleAttribute) ?? "") else { return false }
            return HandsAX.related(field, kAXWindowAttribute).map { CFEqual($0, active) } == true
        }

        func current(_ bound: Bound) -> Bool {
            guard HandsAX.pid(field) == bound.pid, HandsAX.windowID(bound.window) == bound.id,
                  ownerMatches(bound),
                  HandsWindows.sheetElements(of: bound.window).isEmpty,
                  HandsAX.focusedElement(pid: bound.pid).map({ CFEqual($0, field) }) == true,
                  HandsAX.belongs(item.list, to: bound.window),
                  HandsMacExecutor.selectedRow(item.list) == item.row,
                  let row = HandsAX.node(item.row)?.frame, let editor = HandsAX.node(field),
                  editor.axRole == "AXTextField", editor.role == "textbox", !editor.refuses, !editor.secure,
                  let frame = editor.frame, !frame.isEmpty, frame.intersects(row),
                  HandsMacExecutor.selectedRange(field) != nil else { return false }
            return HandsAX.isInside(field, item.row) ||
                HandsAX.parent(field).flatMap { HandsAX.string($0, kAXRoleAttribute) } == "AXApplication"
        }
    }

    func hasFinderEditor(_ bound: Bound) -> Bool {
        guard bound.bundle == "com.apple.finder", let editor = stateLock.withLock({ finderEditor }) else { return false }
        return editor.current(bound)
    }

    func isFinderEditor(_ element: AXUIElement, in bound: Bound) -> Bool? {
        guard bound.bundle == "com.apple.finder", let editor = stateLock.withLock({ finderEditor }),
              CFEqual(element, editor.field) else { return nil }
        return editor.current(bound)
    }

    func beginRename(_ item: FinderItem, in bound: Bound) -> Outcome {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.6
        repeat {
            guard gate.isRunning, !gate.recentInput,
                  !liveInput || NSWorkspace.shared.frontmostApplication?.processIdentifier == bound.pid else { break }
            if let focus = HandsAX.focusedElement(pid: bound.pid), !CFEqual(focus, item.list) {
                let edit = FinderEditor(item: item, field: focus, keyWindow: HandsAX.focusedWindow(pid: bound.pid))
                if edit.current(bound), let value = HandsAX.string(focus, kAXValueAttribute),
                   !value.isEmpty, value == item.name || (value as NSString).deletingPathExtension == item.name
                    || (item.name as NSString).deletingPathExtension == value,
                   gate.isRunning, !gate.recentInput {
                    stateLock.withLock { finderEditor = edit }
                    var result = Outcome(effect: "confirmed", evidence: "focus_changed")
                    result.focus = focus
                    return result
                }
            }
            Thread.sleep(forTimeInterval: 0.025)
        } while ProcessInfo.processInfo.systemUptime < deadline
        var issue = focusFailure(bound, "Return was sent. Check the selected item and its name field before editing.")
        issue.effect = "sent"
        issue.verification = "focus_moved"
        return issue
    }

    /// Some lists keep AX focus while a single selected row owns the inline editor.
    /// Neither the selected row nor a matching name alone is a keyboard destination.
    static func selectedRow(_ list: AXUIElement) -> AXUIElement? {
        guard let role = HandsAX.string(list, kAXRoleAttribute),
              ["AXTable", "AXOutline", "AXList", "AXBrowser"].contains(role),
              let rows = (HandsAX.attribute(list, kAXSelectedRowsAttribute) ?? HandsAX.attribute(list, kAXSelectedChildrenAttribute)) as? [AXUIElement],
              rows.count == 1, let row = rows.first, HandsAX.isInside(row, list) else { return nil }
        return row
    }

    static func inlineEditor(_ list: AXUIElement) -> AXUIElement? {
        guard let row = selectedRow(list) else { return nil }
        var editors = [AXUIElement]()
        let partial = HandsAX.walk(row, budget: 0.08, maxNodes: 80, strict: true, includeOffscreen: true) { item, _, _ in
            if item.focused, item.role == "textbox" { editors.append(item.element) }
            return true
        }
        guard !partial, editors.count == 1, let editor = editors.first, HandsAX.isInside(editor, row),
              let field = HandsAX.node(editor), field.focused, field.secure || (field.enabled && selectedRange(editor) != nil) else { return nil }
        return editor
    }
}
