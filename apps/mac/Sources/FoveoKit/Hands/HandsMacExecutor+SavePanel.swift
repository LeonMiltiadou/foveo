import AppKit
import ApplicationServices

extension HandsMacExecutor {
    /// Keys that AppKit's XPC-backed Open/Save panels and Go to Folder popovers route through the
    /// front responder chain (HID tap) rather than a host-PID-targeted CGEvent.
    static let panelNavigationKeys: Set<String> = [
        "Enter", "Return", "Escape", "Tab",
        "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight",
    ]

    /// True when the window title or focused control identifies a Go to Folder sheet or popover.
    static func isGoToFolderContext(windowTitle: String, fieldName: String, fieldIdentifier: String, fieldRole: String) -> Bool {
        let titleWords = HandsRules.words(windowTitle).joined(separator: " ")
        if titleWords == "go to folder" || titleWords == "go to the folder" { return true }
        let idLower = fieldIdentifier.lowercased()
        if idLower.contains("pathtextfield") || idLower.contains("gotofolder") || idLower.contains("go_to_folder") {
            return true
        }
        let nameLower = fieldName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["textbox", "combobox", "searchbox"].contains(fieldRole),
           nameLower.contains("pathtextfield") || nameLower == "go to folder" || nameLower == "go to the folder" {
            return true
        }
        return false
    }

    /// Pure routing decision for `key` steps: returns `nil` (post via HID tap / front responder)
    /// when targeting an XPC-backed Open/Save panel or Go to Folder sheet/popover; otherwise returns `pid`.
    static func keyEventRecipient(
        key: String,
        pid: pid_t,
        bundle: String,
        hasSavePanel: Bool,
        savePanelInFolderPicker: Bool,
        isGoToFolder: Bool,
        hasPanelServiceCompanion: Bool
    ) -> pid_t? {
        let chord = HandsRules.chord(key)
        let isNavKey = panelNavigationKeys.contains(key) || panelNavigationKeys.contains(chord)
        let isGoToShortcut = chord == SavePanel.goToFolder
        if hasSavePanel {
            if savePanelInFolderPicker {
                return isNavKey ? nil : pid
            }
            return isGoToShortcut ? nil : pid
        }
        if isGoToFolder || HandsWindows.isPanelService(bundle: bundle) || hasPanelServiceCompanion {
            return (isNavKey || isGoToShortcut) ? nil : pid
        }
        return pid
    }

    func hasPanelServiceCompanion(_ bound: Bound) -> Bool {
        if HandsWindows.isPanelService(bundle: bound.bundle) { return true }
        let container = bound.attachedSheet?.sheet ?? bound.window
        let subrole = HandsAX.string(container, kAXSubroleAttribute) ?? ""
        let targetFrame: CGRect? = {
            if let attached = bound.attachedSheet,
               let origin = HandsAX.point(HandsAX.attribute(attached.sheet, kAXPositionAttribute)),
               let size = HandsAX.size(HandsAX.attribute(attached.sheet, kAXSizeAttribute)),
               size.width > 0, size.height > 0 {
                return CGRect(origin: origin, size: size)
            }
            return windowFrame(bound)
        }()
        let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        return HandsWindows.hasPanelServiceOverlap(for: targetFrame, isStandardWindow: subrole == "AXStandardWindow", rows: rows)
    }

    func isGoToFolderTarget(_ bound: Bound, focused field: HandsNode?) -> Bool {
        let attachedTitle = bound.attachedSheet.flatMap { HandsAX.string($0.sheet, kAXTitleAttribute) } ?? ""
        let windowTitle = HandsAX.string(bound.window, kAXTitleAttribute) ?? bound.title
        let title = attachedTitle.isEmpty ? windowTitle : attachedTitle
        if Self.isGoToFolderContext(
            windowTitle: title,
            fieldName: field?.name ?? "",
            fieldIdentifier: field?.identifier ?? "",
            fieldRole: field?.role ?? ""
        ) {
            return true
        }
        // When focus has moved from PathTextField into the completions table/row of an untitled
        // Go to Folder popover window, inspect a small prefix of the non-standard container.
        let container = bound.attachedSheet?.sheet ?? bound.window
        let subrole = HandsAX.string(container, kAXSubroleAttribute) ?? ""
        guard subrole != "AXStandardWindow" else { return false }
        var matched = false
        _ = HandsAX.walk(container, budget: 0.05, maxNodes: 24, includeOffscreen: true) { item, _, _ in
            if Self.isGoToFolderContext(
                windowTitle: "",
                fieldName: item.name,
                fieldIdentifier: item.identifier,
                fieldRole: item.role
            ) {
                matched = true
                return false
            }
            if item.axRole == "AXStaticText" {
                let words = HandsRules.words(item.name).joined(separator: " ")
                if words == "go to folder" || words == "go to the folder" {
                    matched = true
                    return false
                }
            }
            return item.axRole != "AXTable" && item.axRole != "AXOutline" && item.axRole != "AXBrowser"
        }
        return matched
    }

    func shouldRouteKeyViaHID(_ key: String, bound: Bound, field: HandsNode?,
                              isGoToFolder: Bool? = nil, hasPanelCompanion: Bool? = nil) -> Bool {
        if let panel = bound.panel {
            return panel.routesFolderKey(key)
        }
        let chord = HandsRules.chord(key)
        guard Self.panelNavigationKeys.contains(key) || Self.panelNavigationKeys.contains(chord) || chord == SavePanel.goToFolder else {
            return false
        }
        let goTo = isGoToFolder ?? isGoToFolderTarget(bound, focused: field)
        let companion = goTo ? false : (hasPanelCompanion ?? hasPanelServiceCompanion(bound))
        return Self.keyEventRecipient(
            key: key,
            pid: bound.pid,
            bundle: bound.bundle,
            hasSavePanel: false,
            savePanelInFolderPicker: false,
            isGoToFolder: goTo,
            hasPanelServiceCompanion: companion
        ) == nil
    }

    /// True when a standalone modal/popover window (such as macOS Tahoe's Go to Folder) has closed or ordered out.
    func isStandaloneWindowDismissed(_ bound: Bound) -> Bool {
        if HandsAX.isGone(bound.window) { return true }
        if HandsWindows.presence(bound.id, pid: bound.pid) == false { return true }
        if !HandsWindows.list().contains(where: { $0.id == bound.id && $0.pid == bound.pid && $0.onScreen }) {
            if HandsAX.focusedWindow(pid: bound.pid).map({ CFEqual($0, bound.window) || HandsAX.windowID($0) == bound.id }) == true {
                return false
            }
            return true
        }
        return false
    }

    func awaitDismissal(deadline seconds: TimeInterval, settle: HandsSettle, check: () -> Bool) -> Bool {
        if check() { return true }
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while gate.isRunning, !gate.recentInput, ProcessInfo.processInfo.systemUptime < deadline {
            settle.wait(quiet: 0.02, cap: 0.04)
            if check() { return true }
        }
        return check()
    }

    /// AppKit can expose a Save sheet as the keyboard window. Only the single
    /// sheet attached to this document, with its own focused name field, counts.
    struct SavePanel {
        let sheet: AXUIElement
        let field: AXUIElement
        let save: AXUIElement
        let cancel: AXUIElement

        var location: AXUIElement?
        // Remember the transition, without making the new field addressable
        // until a separate semantic look confirms it is still the active one.
        var openedPicker: (sheet: AXUIElement, field: AXUIElement)?
        var needsLook = false

        static let goToFolder = HandsRules.chord("Meta+Shift+g")
        static let allowedKeys: Set<String> = ["Escape", "Enter", "Meta+a", goToFolder]
        static let folderAllowedKeys: Set<String> = [
            "Escape", "Enter", "Return", "Tab",
            "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight",
            "Backspace", "Delete", "Meta+a", goToFolder,
        ]

        func allowsKey(_ key: String) -> Bool {
            let chord = HandsRules.chord(key)
            let allowed = location == nil ? Self.allowedKeys : Self.folderAllowedKeys
            return allowed.contains(key) || allowed.contains(chord)
        }

        /// AppKit puts the file browser before the collapse button in an
        /// expanded sheet. Find the panel controls without traversing any
        /// rows, leaving the ordinary outline budget for the file list.
        func leadingControls() -> [AXUIElement] {
            guard location == nil else { return [field] }
            var controls = [field, save, cancel]
            HandsAX.walk(sheet, budget: 0.12, maxNodes: 96) { node, depth, _ in
                if depth == 0 { return true }
                if node.role == "disclosure", node.frame?.isEmpty != true {
                    controls.append(node.element)
                }
                return !["AXBrowser", "AXOutline", "AXTable", "AXList", "AXRow", "AXSheet", "AXMenu"].contains(node.axRole)
                    && !HandsMacExecutor.isSidebar(node)
            }
            return controls
        }

        func routesFolderKey(_ key: String) -> Bool {
            HandsMacExecutor.keyEventRecipient(
                key: key,
                pid: 1,
                bundle: "",
                hasSavePanel: true,
                savePanelInFolderPicker: location != nil,
                isGoToFolder: false,
                hasPanelServiceCompanion: false
            ) == nil
        }

        /// A failed AX read and a dismissed sheet can both yield an empty list.
        /// Require a live document and positive evidence the old sheet went away.
        func dismissed(_ bound: Bound) -> Bool {
            let target = location ?? sheet
            let parent = location == nil ? bound.window : sheet
            guard HandsAX.windowID(bound.window) == bound.id,
                  let children = HandsAX.attribute(parent, kAXChildrenAttribute) as? [AXUIElement],
                  !children.contains(where: { CFEqual($0, target) }),
                  HandsWindows.sheetElements(of: parent).isEmpty else { return false }
            return HandsAX.isGone(target)
        }

        static func read(_ bound: Bound, previous: SavePanel?) -> SavePanel? {
            let sheets = HandsWindows.sheetElements(of: bound.window)
            // Go to Folder has its own focused field. Only a new look at the
            // single child sheet of the previously identified Save panel may bind it.
            if let previous, sheets.count == 1, let sheet = sheets.first, CFEqual(sheet, previous.sheet),
               let field = HandsAX.focusedElement(pid: bound.pid),
               let child = previous.folderSheet(field: field), HandsAX.pid(child) == bound.pid,
               HandsAX.isInside(field, child),
               let node = HandsAX.node(field), ["textbox", "combobox"].contains(node.role),
               node.focused, !node.secure, !node.refuses {
                let panel = SavePanel(sheet: sheet, field: field, save: previous.save, cancel: previous.cancel,
                                      location: child, openedPicker: previous.openedPicker)
                return panel.current(bound) ? panel : nil
            }
            guard sheets.count == 1, let sheet = sheets.first, HandsAX.pid(sheet) == bound.pid,
                  let field = HandsAX.focusedElement(pid: bound.pid), HandsAX.isInside(field, sheet),
                  let node = HandsAX.node(field), node.axRole == "AXTextField", node.role == "textbox",
                  !node.secure, !node.refuses, node.focused else { return nil }
            var save = HandsAX.related(sheet, kAXDefaultButtonAttribute)
            var cancel = HandsAX.related(sheet, kAXCancelButtonAttribute)
            if save == nil || cancel == nil {
                HandsAX.walk(sheet, budget: 0.18, maxNodes: 240) { item, _, _ in
                    if item.axRole == "AXButton" {
                        if item.name == "Save" { save = item.element }
                        if item.name == "Cancel" { cancel = item.element }
                    }
                    return !["AXScrollArea", "AXTable", "AXOutline", "AXBrowser"].contains(item.axRole)
                }
            }
            guard let save, let cancel, HandsAX.isInside(save, sheet), HandsAX.isInside(cancel, sheet),
                  HandsAX.node(save)?.name == "Save", HandsAX.node(cancel)?.name == "Cancel",
                  node.identifier.lowercased().contains("save") || node.name.lowercased().contains("save as")
                    || node.identifier == "NSSavePanelNameField" else { return nil }
            return SavePanel(sheet: sheet, field: field, save: save, cancel: cancel)
        }

        private func folderSheet(field: AXUIElement) -> AXUIElement? {
            let nested = HandsWindows.sheetElements(of: sheet)
            guard nested.count == 1, let child = nested.first,
                  HandsWindows.sheetElements(of: child).isEmpty else { return nil }
            if let openedPicker {
                guard CFEqual(child, openedPicker.sheet), CFEqual(field, openedPicker.field) else { return nil }
            }
            // AppKit no longer announces Go to Folder on a repeat visit.
            // Without the prompt, require both objects captured at dispatch
            // and the complete native layout. Never inspect suggestion names.
            var prompt = false, table = false, unexpected = false
            var fields = 0, buttons = 0
            var layout = [String]()
            let partial = HandsAX.walk(child, budget: 0.2, maxNodes: 48, strict: true, includeOffscreen: true) { item, depth, parents in
                if depth == 1 { layout.append(item.axRole) }
                if item.identifier.lowercased().contains("gotofolder") { prompt = true }
                if depth > 0, item.axRole == "AXSheet" { unexpected = true; return false }
                switch item.axRole {
                case "AXSheet", "AXStaticText":
                    let label = HandsRules.words(item.name).joined(separator: " ")
                    if label == "go to folder" || label == "go to the folder" { prompt = true }
                case "AXTextField", "AXComboBox":
                    fields += 1
                    if !CFEqual(item.element, field) { unexpected = true }
                    return false
                case "AXButton" where depth == 1:
                    // The full AppKit tree includes a button beside the path
                    // field. It is never a press target in this nested sheet.
                    buttons += 1
                    return false
                case "AXScrollArea", "AXGroup": break
                case "AXTable":
                    if table || depth != 2 || parents.last?.axRole != "AXScrollArea" { unexpected = true }
                    table = true
                    return false
                case "AXScrollBar": return false
                default: unexpected = true
                }
                return true
            }
            let captured = openedPicker != nil && layout == ["AXStaticText", "AXButton", "AXTextField", "AXScrollArea"]
            guard !partial, !unexpected, fields == 1, buttons <= 1, table, prompt || captured else { return nil }
            return child
        }

        func attached(_ bound: Bound) -> Bool {
            guard HandsAX.windowID(bound.window) == bound.id, HandsAX.pid(sheet) == bound.pid,
                  HandsWindows.sheetElements(of: bound.window).contains(where: { CFEqual($0, sheet) }),
                  HandsAX.pid(field) == bound.pid, HandsAX.isInside(field, location ?? sheet),
                  HandsAX.string(field, kAXRoleAttribute) != nil else { return false }
            guard let location else { return true }
            return HandsWindows.sheetElements(of: sheet).contains(where: { CFEqual($0, location) })
        }

        func current(_ bound: Bound) -> Bool {
            guard !needsLook else { return false }
            let sheets = HandsWindows.sheetElements(of: bound.window)
            guard sheets.count == 1, let now = sheets.first, CFEqual(now, sheet),
                  HandsAX.windowID(bound.window) == bound.id, HandsAX.pid(sheet) == bound.pid,
                  let active = HandsAX.focusedWindow(pid: bound.pid),
                  CFEqual(active, bound.window) || CFEqual(active, sheet) || location.map({ CFEqual(active, $0) }) == true,
                  let owner = HandsAX.focusedElement(pid: bound.pid), CFEqual(owner, field),
                  HandsAX.isInside(field, location ?? sheet), HandsAX.pid(field) == bound.pid,
                  let node = HandsAX.node(field), node.focused, !node.secure, !node.refuses else { return false }
            let nested = HandsWindows.sheetElements(of: sheet)
            if let location {
                // AppKit rebuilds the background panel as it displays path
                // completions. Only the exact previously identified child and
                // field may receive input. A new look must rebind Save afterwards.
                return nested.count == 1 && CFEqual(nested[0], location) && CFEqual(active, location)
                    && HandsAX.pid(location) == bound.pid && HandsWindows.sheetElements(of: location).isEmpty
                    && ["textbox", "combobox"].contains(node.role)
            }
            return nested.isEmpty && HandsAX.isInside(save, sheet) && HandsAX.isInside(cancel, sheet)
                && HandsAX.node(save)?.name == "Save" && HandsAX.node(cancel)?.name == "Cancel"
        }
    }

    /// Only observe the immediate result of the verified shortcut. Never
    /// authorize another child that later appears in the same Save panel.
    @discardableResult
    func observeFolderPicker(_ bound: Bound, input: Int64, pauses: Int64, settle: HandsSettle) -> Bool {
        guard let panel = bound.panel, panel.location == nil else { return false }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.55
        var first: AXUIElement?
        let sheetID = HandsAX.windowID(panel.sheet)
        while gate.isRunning, gate.inputStamp == input, gate.observe().pauses == pauses, takeover.isActive,
              frontmostMatches(bound) {
            let nested = HandsWindows.sheetElements(of: panel.sheet)
            if let child = nested.first {
                guard nested.count == 1, HandsAX.pid(child) == bound.pid else { return false }
                if let first, !CFEqual(first, child) { return false }
                first = child
                if HandsAX.focusedWindow(pid: bound.pid).map({ CFEqual($0, child) }) == true,
                   let field = HandsAX.focusedElement(pid: bound.pid), HandsAX.isInside(field, child),
                   let node = HandsAX.node(field), ["textbox", "combobox"].contains(node.role),
                   node.focused, !node.secure, !node.refuses,
                   gate.isRunning, gate.inputStamp == input, gate.observe().pauses == pauses {
                    stateLock.withLock {
                        guard let prior = observations[bound.id]?.matching(bound)?.panel, prior.location == nil,
                              CFEqual(prior.sheet, panel.sheet), CFEqual(prior.field, panel.field) else { return }
                        observations[bound.id]?.panel?.openedPicker = (child, field)
                    }
                    return true
                }
            } else if let active = HandsAX.focusedWindow(pid: bound.pid),
                      HandsAX.string(active, kAXRoleAttribute) != "AXSheet",
                      let activeID = HandsAX.windowID(active),
                      activeID != bound.id, activeID != sheetID,
                      !CFEqual(active, bound.window), !CFEqual(active, panel.sheet) {
                return false
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
            settle.wait(quiet: 0.02, cap: 0.04)
        }
        return false
    }

    /// An observed attached sheet or same-app child modal/floating panel (such as Finder's
    /// Go to Folder sheet or an NSOpenPanel) bound to a parent document window after a look.
    /// Unexpected sheets that appear without a look still remain blocked until observed.
    struct AttachedSheet {
        let sheet: AXUIElement
        let windowID: CGWindowID?
        let isChildWindow: Bool

        static func read(_ bound: Bound) -> AttachedSheet? {
            let sheets = HandsWindows.sheetElements(of: bound.window)
            if sheets.count == 1, let sheet = sheets.first,
               HandsAX.pid(sheet) == bound.pid,
               HandsWindows.sheetElements(of: sheet).isEmpty {
                return AttachedSheet(sheet: sheet, windowID: HandsAX.windowID(sheet), isChildWindow: false)
            }
            guard sheets.isEmpty,
                  let active = HandsAX.focusedWindow(pid: bound.pid),
                  !CFEqual(active, bound.window),
                  HandsAX.pid(active) == bound.pid,
                  let activeID = HandsAX.windowID(active), activeID != bound.id,
                  HandsWindows.sheetElements(of: active).isEmpty,
                  HandsGuard.stop(pid: bound.pid, window: activeID, title: HandsAX.string(active, kAXTitleAttribute) ?? "", chromeHands: false) == nil else {
                return nil
            }
            let role = HandsAX.string(active, kAXRoleAttribute) ?? ""
            let subrole = HandsAX.string(active, kAXSubroleAttribute) ?? ""
            let modal = HandsAX.attribute(active, kAXModalAttribute) as? Bool == true
            let app = AXUIElementCreateApplication(bound.pid)
            HandsAX.setTimeout(app)
            let parentIsMain = HandsAX.related(app, kAXMainWindowAttribute).map { CFEqual($0, bound.window) } == true
            guard HandsWindows.isAttachedChild(role: role, subrole: subrole, modal: modal, isSheetOfParent: false, parentIsMain: parentIsMain) else {
                return nil
            }
            return AttachedSheet(sheet: active, windowID: activeID, isChildWindow: true)
        }

        func current(_ bound: Bound) -> Bool {
            guard HandsAX.windowID(bound.window) == bound.id,
                  !HandsAX.isGone(sheet),
                  HandsAX.pid(sheet) == bound.pid,
                  HandsWindows.sheetElements(of: sheet).isEmpty else { return false }
            if !isChildWindow {
                let sheets = HandsWindows.sheetElements(of: bound.window)
                guard sheets.count == 1, CFEqual(sheets[0], sheet) else { return false }
            }
            guard let active = HandsAX.focusedWindow(pid: bound.pid) else { return false }
            if CFEqual(active, sheet) || CFEqual(active, bound.window) { return true }
            if let activeID = HandsAX.windowID(active) {
                if let windowID, windowID != bound.id, activeID == windowID { return true }
                if !isChildWindow, HandsWindows.sheetIDs(of: bound.window, pid: bound.pid).contains(activeID) { return true }
            }
            return false
        }

        func dismissed(_ bound: Bound) -> Bool {
            if isChildWindow {
                if HandsAX.isGone(sheet) { return true }
                if let windowID, HandsWindows.presence(windowID, pid: bound.pid) == false { return true }
                if let windowID, !HandsWindows.list().contains(where: { $0.id == windowID && $0.pid == bound.pid && $0.onScreen }) {
                    return true
                }
                return false
            }
            guard HandsAX.windowID(bound.window) == bound.id,
                  let children = HandsAX.attribute(bound.window, kAXChildrenAttribute) as? [AXUIElement],
                  !children.contains(where: { CFEqual($0, sheet) }),
                  HandsWindows.sheetElements(of: bound.window).isEmpty else { return false }
            return true
        }

        func owns(_ element: AXUIElement, in bound: Bound) -> Bool {
            guard current(bound) else { return false }
            if CFEqual(element, sheet) || HandsAX.isInside(element, sheet) || HandsAX.belongs(element, to: sheet) { return true }
            if let windowID, windowID != bound.id, HandsAX.pid(element) == bound.pid, HandsAX.windowID(element) == windowID { return true }
            return false
        }
    }
}
