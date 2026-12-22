import AppKit
import ApplicationServices

extension HandsMacExecutor {
    /// Container AX roles that hold selectable Finder items across List View (`AXOutline`/`AXTable`),
    /// Column View (`AXBrowser`/`AXList`), and Icon View (`AXGroup`/`AXLayoutArea`).
    static let finderContainerRoles: Set<String> = ["AXTable", "AXOutline", "AXList", "AXBrowser", "AXGroup", "AXLayoutArea"]
    static let finderItemRoles: Set<String> = ["AXRow", "AXGroup", "AXCell", "AXLayoutItem", "AXImage"]

    /// Pure single-selection resolver: prefers non-empty `selectedRows` (List/Column View), falling back
    /// to `selectedChildren` (Icon View, where `AXSelectedRows` is absent or an empty array `[]`).
    /// Multi-selection (count > 1) in either list returns `nil`.
    static func singleSelected<T>(rows: [T]?, children: [T]?) -> T? {
        if let rows, !rows.isEmpty {
            return rows.count == 1 ? rows.first : nil
        }
        if let children, !children.isEmpty {
            return children.count == 1 ? children.first : nil
        }
        return nil
    }

    /// Pure confirmation check for Finder Icon View item selection after a press/click:
    /// succeeds when either the container's single selection matches the item (or its wrapper)
    /// or (when not multi-selected) the item's own `AXSelected` attribute is true, AND the item
    /// still has the same filename.
    static func finderIconSelectionConfirmed(containerSelectedMatchesTarget: Bool, directSelectedAttribute: Bool?,
                                             containerSelectionCount: Int = 0,
                                             targetNameBefore: String, targetNameAfter: String?) -> Bool {
        guard !targetNameBefore.isEmpty, targetNameAfter == targetNameBefore else { return false }
        if containerSelectedMatchesTarget { return true }
        guard containerSelectionCount <= 1 else { return false }
        return directSelectedAttribute == true
    }

    /// Reads the single selected item from a Finder view container (List, Column, or Icon View).
    static func finderSingleSelected(in container: AXUIElement) -> AXUIElement? {
        guard let role = HandsAX.string(container, kAXRoleAttribute),
              finderContainerRoles.contains(role) else { return nil }
        let rows = HandsAX.attribute(container, kAXSelectedRowsAttribute) as? [AXUIElement]
        let children = HandsAX.attribute(container, kAXSelectedChildrenAttribute) as? [AXUIElement]
        guard let item = singleSelected(rows: rows, children: children),
              HandsAX.isInside(item, container) else { return nil }
        return item
    }

    /// Resolves `(list, item)` for a Finder rename/duplicate keyboard step whether focus sits on the
    /// List/Outline/Browser/Icon-View container, an enclosing ScrollArea, or the selected icon item itself.
    static func finderSelectedItem(from target: AXUIElement, in bound: Bound) -> (list: AXUIElement, item: AXUIElement)? {
        guard bound.bundle == "com.apple.finder" else { return nil }
        if let item = finderSingleSelected(in: target) {
            return (target, item)
        }
        let role = HandsAX.string(target, kAXRoleAttribute) ?? ""
        if role == "AXScrollArea", let children = HandsAX.attribute(target, kAXChildrenAttribute) as? [AXUIElement] {
            for child in children.prefix(8) {
                if let item = finderSingleSelected(in: child) {
                    return (child, item)
                }
            }
        }
        if finderItemRoles.contains(role), let parent = HandsAX.parent(target),
           let selected = finderSingleSelected(in: parent), CFEqual(selected, target) {
            return (parent, target)
        }
        return nil
    }

    /// Extracts the visible filename of a Finder row (List View) or icon item (Icon View).
    static func finderItemLabel(_ item: AXUIElement) -> (element: AXUIElement, name: String)? {
        var label: HandsNode?
        HandsAX.walk(item, budget: 0.1, maxNodes: 80) { node, _, _ in
            if label == nil, !node.secure, ["AXTextField", "AXStaticText"].contains(node.axRole),
               !(node.valueText ?? node.name).isEmpty { label = node }
            return label == nil
        }
        if let label, let name = label.valueText ?? (label.name.isEmpty ? nil : label.name) {
            return (label.element, name)
        }
        // Finder Icon View exposes the filename directly on the icon element via AXFilename or AXTitle/AXDescription.
        if let node = HandsAX.node(item), !node.secure {
            let direct = HandsAX.string(item, "AXFilename") ?? node.valueText ?? node.name
            if !direct.isEmpty { return (item, direct) }
        }
        return nil
    }

    /// A Finder shortcut acts on the selection, even if a different item
    /// was named in an earlier step. Pin the row/item and its visible name together.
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
                    guard let found = HandsMacExecutor.finderItemLabel(row) else { return nil }
                    return FinderItem(list: here, row: row, label: found.element, name: found.name)
                }
                if let candidate = row, HandsMacExecutor.finderContainerRoles.contains(role),
                   !CFEqual(here, candidate),
                   let selected = HandsMacExecutor.finderSingleSelected(in: here),
                   CFEqual(selected, candidate),
                   let found = HandsMacExecutor.finderItemLabel(candidate) {
                    return FinderItem(list: here, row: candidate, label: found.element, name: found.name)
                }
                if row == nil, HandsMacExecutor.finderItemRoles.contains(role) {
                    if let container = HandsAX.parent(here),
                       let containerRole = HandsAX.string(container, kAXRoleAttribute),
                       HandsMacExecutor.finderContainerRoles.contains(containerRole) {
                        if let selected = HandsMacExecutor.finderSingleSelected(in: container),
                           CFEqual(selected, here),
                           let found = HandsMacExecutor.finderItemLabel(here) {
                            return FinderItem(list: container, row: here, label: found.element, name: found.name)
                        }
                        // Unselected Finder Icon View item (e.g. `img "draft-v1.txt"` inside an AXGroup/AXLayoutArea
                        // exposing AXSelectedChildren) so `press` selects and confirms it cleanly.
                        let isIconFile = HandsAX.string(here, "AXFilename") != nil
                            || HandsAX.attribute(here, "AXURL") != nil
                            || containerRole == "AXLayoutArea"
                        let containerSupportsSelection = containerRole == "AXLayoutArea"
                            || HandsAX.attribute(container, kAXSelectedChildrenAttribute) != nil
                        if isIconFile, containerSupportsSelection,
                           let found = HandsMacExecutor.finderItemLabel(here) {
                            return FinderItem(list: container, row: here, label: found.element, name: found.name)
                        }
                    }
                    row = here
                }
                parent = HandsAX.parent(here)
            }
            return nil
        }

        func selected(in bound: Bound) -> Bool {
            guard HandsAX.belongs(list, to: bound.window),
                  CFEqual(label, row) || HandsAX.isInside(label, row),
                  let current = HandsAX.node(label), !current.secure else { return false }
            let selectedRows = HandsAX.attribute(list, kAXSelectedRowsAttribute) as? [AXUIElement]
            let selectedKids = HandsAX.attribute(list, kAXSelectedChildrenAttribute) as? [AXUIElement]
            let selectionCount = max(selectedRows?.count ?? 0, selectedKids?.count ?? 0)
            let containerMatches = HandsMacExecutor.finderSingleSelected(in: list).map {
                CFEqual($0, row) || HandsAX.isInside(row, $0) || HandsAX.isInside($0, row)
            } == true
            let directSelected = HandsAX.attribute(row, kAXSelectedAttribute) as? Bool
            let currentName = CFEqual(label, row)
                ? (HandsAX.string(label, "AXFilename") ?? current.valueText ?? current.name)
                : (current.valueText ?? current.name)
            return HandsMacExecutor.finderIconSelectionConfirmed(
                containerSelectedMatchesTarget: containerMatches,
                directSelectedAttribute: directSelected,
                containerSelectionCount: selectionCount,
                targetNameBefore: name,
                targetNameAfter: currentName
            )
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
                  HandsMacExecutor.finderSingleSelected(in: item.list).map({ CFEqual($0, item.row) }) == true,
                  let row = HandsAX.node(item.row)?.frame, let editor = HandsAX.node(field),
                  editor.axRole == "AXTextField", editor.role == "textbox", !editor.refuses, !editor.secure,
                  let frame = editor.frame, !frame.isEmpty, frame.intersects(row),
                  HandsMacExecutor.selectedRange(field) != nil else { return false }
            return HandsAX.isInside(field, item.row) || HandsAX.isInside(field, item.list) ||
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
              ["AXTable", "AXOutline", "AXList", "AXBrowser"].contains(role) else { return nil }
        let rows = HandsAX.attribute(list, kAXSelectedRowsAttribute) as? [AXUIElement]
        let children = HandsAX.attribute(list, kAXSelectedChildrenAttribute) as? [AXUIElement]
        guard let row = singleSelected(rows: rows, children: children),
              HandsAX.isInside(row, list) else { return nil }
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
