import AppKit
import ApplicationServices

extension HandsMacExecutor {
    /// The app's floating palettes and owned non-standard child panels/popovers on this Space,
    /// by Accessibility (e.g. Numbers' formula box & Chart picker). Never sibling standard windows
    /// and never Foveo's own pill.
    func palettesNow(_ bound: Bound) -> [(id: CGWindowID, element: AXUIElement, title: String)] {
        let app = AXUIElementCreateApplication(bound.pid)
        HandsAX.setTimeout(app)
        let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        let shown = Set(rows.compactMap { ($0[kCGWindowNumber as String] as? Int).map(CGWindowID.init) })
        var out = [(id: CGWindowID, element: AXUIElement, title: String)]()
        var seenElements = [AXUIElement]()
        var seenIDs = Set<CGWindowID>([bound.id])

        func appendIfNew(id: CGWindowID, element: AXUIElement, title: String) {
            if id != 0, seenIDs.contains(id) { return }
            if seenElements.contains(where: { CFEqual($0, element) }) { return }
            if id != 0 { seenIDs.insert(id) }
            seenElements.append(element)
            out.append((id, element, title))
        }

        for window in HandsAX.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
            guard let id = HandsAX.windowID(window), id != bound.id, shown.contains(id),
                  bound.pid != getpid() || HandsGuard.isOwnAllowed(id),
                  HandsWindows.paletteSubroles.contains(HandsAX.string(window, kAXSubroleAttribute) ?? "") else { continue }
            appendIfNew(id: id, element: window, title: HandsAX.string(window, kAXTitleAttribute) ?? "")
        }

        // Extend palettes with owned non-standard popovers/floating panels (e.g. Numbers formula box
        // & Chart picker) for native non-browser apps; browsers do not use floating inspector popovers
        // and scanning their AXWindow children/popovers on every resolve adds latency and bubble noise.
        if !Self.webBrowsers.contains(bound.bundle) && !isChromium(bound.pid) {
            for child in HandsWindows.ownedChildren(of: bound, rows: rows) {
                guard child.kind == .popover || child.kind == .floatingPanel,
                      child.pid == bound.pid,
                      let element = child.element,
                      child.subrole != "AXStandardWindow" else { continue }
                if let id = child.id {
                    guard id != bound.id, bound.pid != getpid() || HandsGuard.isOwnAllowed(id) else { continue }
                    if child.kind == .floatingPanel, !shown.contains(id) { continue }
                }
                let title = HandsAX.string(element, kAXTitleAttribute) ?? ""
                appendIfNew(id: child.id ?? 0, element: element, title: title)
            }
        }
        return out
    }

    /// Record every visible candidate before dispatch, including ones whose
    /// owner is unclear. A later ownership check cannot make an old menu new.
    func visibleMenuCandidates(_ bound: Bound) -> [AXUIElement] {
        var candidates = [AXUIElement]()
        func add(_ menu: AXUIElement) { if !candidates.contains(where: { CFEqual($0, menu) }) { candidates.append(menu) } }
        menuWatch.menus(pid: bound.pid).forEach { add($0.menu) }
        if let pressed = menuWatch.menuAtLastPress(pid: bound.pid) { add(pressed) }
        HandsAX.openMenus(pid: bound.pid).forEach(add)
        return candidates.filter { menu in
            guard let size = HandsAX.size(HandsAX.attribute(menu, kAXSizeAttribute)) else { return false }
            return size.width >= 1 && size.height >= 1
        }
    }

    /// A native menu can capture input even if the previous editor still
    /// reports focus. Only a page menu with a proven inactive owner can be
    /// disregarded. A frame or the age of a notification proves neither.
    func keyboardMenu(_ bound: Bound, observedOnly: Bool = false, includeLastPress: Bool = false) -> Outcome? {
        guard Self.webBrowsers.contains(bound.bundle) else { return nil }
        let observed = menuWatch.menus(pid: bound.pid)
        var menus = observed.map { ($0.menu, "notification") }
        if !observedOnly {
            for menu in HandsAX.openMenus(pid: bound.pid) where !menus.contains(where: { CFEqual($0.0, menu) }) {
                menus.append((menu, "accessibility"))
            }
            if includeLastPress, let menu = menuWatch.menuAtLastPress(pid: bound.pid),
               !menus.contains(where: { CFEqual($0.0, menu) }) {
                menus.append((menu, "pointer"))
            }
        }
        for (menu, source) in menus {
            let owner = HandsAX.related(menu, kAXWindowAttribute)
            let id = owner.flatMap(HandsAX.windowID)
            let page = Self.inWebArea(menu)
            if source == "notification", let entry = observed.first(where: { CFEqual($0.menu, menu) }),
               let original = entry.owner, CFEqual(original.window, bound.window),
               owner.map({ CFEqual($0, bound.window) }) ?? true {
                if checkDismissal(entry, page: original.page, in: bound) { continue }
                if page, let tab = original.tab, HandsAX.isInside(menu, original.page),
                   let editor = keyboardFocus(bound), let field = HandsAX.node(editor),
                   field.focused, !field.secure, !field.refuses, ["textbox", "searchbox", "combobox"].contains(field.role),
                   let current = pageTabs(bound), !CFEqual(original.page, current.page),
                   HandsAX.isInside(editor, current.page), !HandsAX.isInside(menu, current.page),
                   current.tabs.contains(where: { CFEqual($0.element, tab) && !$0.selected }),
                   current.tabs.filter({ $0.selected }).count == 1 { continue }
            }
            if page, let owner, let id, HandsAX.pid(owner) == bound.pid,
               HandsAX.string(owner, kAXSubroleAttribute) == "AXStandardWindow",
               HandsAX.isInside(menu, owner), let editor = keyboardFocus(bound),
               !HandsAX.isInside(editor, menu), let field = HandsAX.node(editor),
               field.focused, !field.secure, !field.refuses, ["textbox", "searchbox", "combobox"].contains(field.role) {
                if id != bound.id, HandsWindows.respondingWindows(bound.pid)?.contains(where: { CFEqual($0, owner) }) == true {
                    continue
                }
                if CFEqual(owner, bound.window), inactivePageMenu(menu, editor: editor, in: bound) { continue }
            }
            let window = id.map { "window:\($0)" } ?? "unknown"
            let updating = menus.count == 1 && source == "notification" && observed.first?.updatingAddress == true
            let kind = updating ? "address suggestions updating" : (page ? "page" : "native or unresolved")
            return Outcome(status: "failed", stop: "focus_elsewhere",
                           detail: "A menu may take keyboard input. Menu source: \(source) (\(kind)). Owning window: \(window). Target window:\(bound.id).",
                           blockedByMenu: true, updatingAddress: updating ? menu : nil)
        }
        return nil
    }

    /// Only reconcile an Escape for a specific page menu that held keyboard
    /// focus. Native menus can keep focus in the editor even while capturing keys.
    func focusedPageMenu(in menus: [HandsMenuWatch.Opened], focus: AXUIElement,
                         bound: Bound) -> (HandsMenuWatch.Opened, AXUIElement)? {
        guard let entry = menus.first(where: {
                  HandsAX.string($0.menu, kAXRoleAttribute) == "AXMenu" && HandsAX.isInside(focus, $0.menu)
              }), let page = Self.webArea(bound.window), HandsAX.isInside(entry.menu, page) else { return nil }
        return (entry, page)
    }

    @discardableResult
    func checkDismissal(_ entry: HandsMenuWatch.Opened, page: AXUIElement, in bound: Bound) -> Bool {
        guard let focus = keyboardFocus(bound), HandsAX.isInside(focus, page),
              !HandsAX.isInside(focus, entry.menu), HandsAX.openMenus(pid: bound.pid).isEmpty,
              Self.webArea(bound.window).map({ CFEqual($0, page) }) == true else { return false }
        // An absent close notification, a focus change or a partial read
        // alone cannot establish that the menu actually left the document.
        var foundFocus = false, foundMenu = false
        let partial = HandsAX.walk(page, budget: 0.2, strict: true, includeOffscreen: true) { item, _, _ in
            if CFEqual(item.element, focus) { foundFocus = true }
            if item.axRole == "AXMenu" || CFEqual(item.element, entry.menu) { foundMenu = true }
            return !foundMenu
        }
        guard !partial, foundFocus, !foundMenu, keyboardFocus(bound).map({ CFEqual($0, focus) }) == true else { return false }
        return menuWatch.dismissed(entry)
    }

    /// Chrome can detach a background page from AXWindow while keeping
    /// its menu alive. Remember its exact page and selected native tab
    /// while the menu still has focus, never by title or screen position.
    func rememberMenuOwner(_ bound: Bound) {
        guard Self.webBrowsers.contains(bound.bundle) else { return }
        let candidates = menuWatch.menus(pid: bound.pid).filter { $0.owner == nil }
        guard !candidates.isEmpty, let focus = HandsAX.focusedElement(pid: bound.pid),
              let entry = candidates.first(where: {
                  HandsAX.string($0.menu, kAXRoleAttribute) == "AXMenu" && HandsAX.isInside(focus, $0.menu)
              }), HandsAX.belongs(entry.menu, to: bound.window),
              let current = pageTabs(bound), HandsAX.isInside(entry.menu, current.page) else { return }
        let selected = current.tabs.filter { $0.selected }
        menuWatch.remember(.init(window: bound.window, page: current.page,
                                 tab: selected.count == 1 ? selected.first?.element : nil), for: entry)
    }

    private func pageTabs(_ bound: Bound) -> (page: AXUIElement, tabs: [HandsNode])? {
        var pages = [AXUIElement](), tabs = [HandsNode]()
        // A failed selection read is not evidence that the old tab is inactive.
        var unreadableSelection = false
        let partial = HandsAX.walk(bound.window, budget: 0.3, strict: true, includeOffscreen: true) { item, _, _ in
            if item.axRole == "AXWebArea" { pages.append(item.element); return false }
            if (item.role == "tab" || item.axRole == "AXTabGroup") && item.focusOrSelectionFailed {
                unreadableSelection = true
            }
            if item.role == "tab" { tabs.append(item) }
            return true
        }
        guard !partial, !unreadableSelection, pages.count == 1, let active = pages.first else { return nil }
        return (active, tabs)
    }

    /// The focused editor must be in the only exposed page. A different
    /// frame in that page is still active. A partial read cannot clear a menu.
    private func inactivePageMenu(_ menu: AXUIElement, editor: AXUIElement, in bound: Bound) -> Bool {
        guard let currentPage = pageTabs(bound), currentPage.tabs.count > 1,
              currentPage.tabs.filter({ $0.selected }).count == 1 else { return false }
        let active = currentPage.page
        guard HandsAX.isInside(editor, active), !HandsAX.isInside(menu, active) else { return false }
        // Confirm the chain through a separate web area all the way to
        // this window. A missing parent must never imply an inactive tab.
        var current = HandsAX.parent(menu)
        var page = false
        for _ in 0..<48 {
            guard let here = current, !CFEqual(here, active) else { return false }
            if CFEqual(here, bound.window) { return page }
            if HandsAX.string(here, kAXRoleAttribute) == "AXWebArea" { page = true }
            current = HandsAX.parent(here)
        }
        return false
    }

    /// Reading or pressing a menu still requires ownership by this window,
    /// its sheets or its palettes.
    func menusNow(_ bound: Bound) -> [AXUIElement] {
        let showing = visibleMenuCandidates(bound)
        guard !showing.isEmpty else { return [] }
        let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        let windows = Self.menuWindows(rows, pid: bound.pid)
        let frame = windows.first { $0.id == bound.id }?.bounds
        let own = companions(bound).union([bound.id])
        return showing.filter { menu in
            guard let origin = HandsAX.point(HandsAX.attribute(menu, kAXPositionAttribute)),
                  let size = HandsAX.size(HandsAX.attribute(menu, kAXSizeAttribute)) else { return false }
            let rect = CGRect(origin: origin, size: size)
            if Self.menuBelongs(rect, to: own, windows: windows) { return true }
            // A menu this plan's own step opened in this window just now, close by: the app's other windows may lie
            // under parts of it, but it is still this window's.
            guard let frame, menuWatch.openedByStep(menu, window: bound.id) else { return false }
            return frame.insetBy(dx: -400, dy: -400).contains(rect)
        }
    }

    /// The app's windows a menu can open over, front to back: normal-layer windows that show. A fully
    /// transparent window (the helper layers Catalyst and Freeform keep over a board) is never one.
    static func menuWindows(_ rows: [[String: Any]], pid: pid_t) -> [(id: CGWindowID, bounds: CGRect)] {
        rows.compactMap { row in
            guard (row[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid, row[kCGWindowLayer as String] as? Int ?? 0 == 0,
                  (row[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let number = row[kCGWindowNumber as String] as? Int,
                  let raw = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: raw) else { return nil }
            return (CGWindowID(number), frame)
        }
    }

    /// A menu opens at the point it was asked for, over that window: each corner of the menu that lies over
    /// one of the app's windows (front to back) must lie over one of `own`, and at least one does.
    static func menuBelongs(_ menu: CGRect, to own: Set<CGWindowID>, windows: [(id: CGWindowID, bounds: CGRect)]) -> Bool {
        let inner = menu.insetBy(dx: 1, dy: 1)
        guard !inner.isNull, !inner.isEmpty else { return false }
        var over = false
        for corner in [CGPoint(x: inner.minX, y: inner.minY), CGPoint(x: inner.maxX, y: inner.minY),
                       CGPoint(x: inner.minX, y: inner.maxY), CGPoint(x: inner.maxX, y: inner.maxY)] {
            guard let front = windows.first(where: { $0.bounds.contains(corner) }) else { continue }
            guard own.contains(front.id) else { return false }
            over = true
        }
        return over
    }

    /// An inactive application's menu describes its current document, not every
    /// window of that process. Reading never raises it or changes keyboard focus.
    func menuWindow(_ bound: Bound) -> Bool {
        guard HandsWindows.sheetElements(of: bound.window).isEmpty else { return false }
        let app = AXUIElementCreateApplication(bound.pid)
        HandsAX.setTimeout(app)
        guard let current = HandsAX.related(app, kAXFocusedWindowAttribute) ?? HandsAX.related(app, kAXMainWindowAttribute) else { return false }
        return CFEqual(current, bound.window) && HandsAX.windowID(current) == bound.id
    }

    /// A text selection the plan made itself (select all, Shift with an arrow): the element and its range.
    struct SelectionMark {
        let element: AXUIElement
        let range: String

        /// How many characters it selects.
        var length: Int { Int(range.split(separator: ":").last ?? "") ?? 0 }

        /// On the owner thread. Nil when nothing is selected there.
        static func read(_ element: AXUIElement) -> SelectionMark? {
            guard let range = HandsMacExecutor.selectedRange(element), !range.hasSuffix(":0") else { return nil }
            return SelectionMark(element: element, range: range)
        }
    }

    /// The step that opened the menu a later step chooses in, to open it again the same way.
    struct MenuOpener {
        let step: JSONObject
        let menu: AXUIElement
        /// The control it pressed, if it pressed one by target.
        let fingerprint: String?
        let pointer: PointerRead?
    }

    static func selectionRange(_ element: AXUIElement) -> CFRange? {
        guard let value = HandsAX.attribute(element, kAXSelectedTextRangeAttribute), CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    static func selectedRange(_ element: AXUIElement) -> String? {
        guard let range = selectionRange(element) else { return nil }
        return "\(range.location):\(range.length)"
    }

    /// A step that opens a menu: a right click, or a press on a menu or pop-up button.
    static func opensMenu(_ step: JSONObject, _ node: HandsNode?) -> Bool {
        switch step.string("do") {
        case "click_at": return step["button"] as? String == "right"
        case "press": return ["AXMenuButton", "AXPopUpButton"].contains(node?.axRole ?? "")
        default: return false
        }
    }

    /// A menu elsewhere in the window may belong to another actor. Only the
    /// menu at this button or actual pointer down can carry a choice forward.
    func openedMenu(in bound: Bound, before: [AXUIElement], control: HandsNode?, timeout: TimeInterval) -> AXUIElement? {
        let anchor: CGRect
        if let control {
            guard let frame = control.frame, !frame.isEmpty else { return nil }
            anchor = frame
        } else {
            guard let point = menuWatch.pressPoint(pid: bound.pid, window: bound.id) else { return nil }
            anchor = CGRect(origin: point, size: .zero)
        }
        let nearby = anchor.insetBy(dx: -12, dy: -16)
        let found = menuWatch.waitForMenu(before: before, timeout: timeout) {
            Self.onOwner(bound.pid) {
                menusNow(bound).filter { menu in
                    // In-process menus have no AX observer. They must still be
                    // new since the pre-dispatch snapshot and at this anchor.
                    guard HandsAX.pid(menu) == bound.pid,
                          bound.pid == getpid() || menuWatch.openedByStep(menu, window: bound.id),
                          let frame = HandsAX.node(menu)?.frame, !frame.isEmpty else { return false }
                    return frame.intersects(nearby)
                }
            }
        }
        return gate.isRunning ? found : nil
    }

    /// Pure check for whether typing into a verified native browser toolbar address/search field
    /// with the entire current value selected should be permitted to replace the selection.
    /// Document `AXTextArea` editors and web page inputs are never eligible (`isBrowserToolbar == false`).
    static func allowsBrowserToolbarFullSelection(
        verb: String,
        isBrowserToolbar: Bool,
        selectedRange: CFRange?,
        valueLengthUTF16: Int?,
        selectedText: String
    ) -> Bool {
        guard verb == "type", isBrowserToolbar, let len = valueLengthUTF16, len > 0 else { return false }
        if let range = selectedRange {
            return range.location == 0 && range.length == len
        }
        return !selectedText.isEmpty && selectedText.utf16.count == len
    }

    /// Never read a selection from whichever document happens to be in front.
    func selectionGuard(_ step: JSONObject, element: AXUIElement, selection: SelectionMark?) -> (reason: String, detail: String)? {
        let verb = step.string("do")
        let key = step.string("key")
        guard verb == "type" || HandsKeys.replacesSelection(key) else { return nil }
        // Return in a one-line field submits it rather than typing over what is selected there.
        let role = HandsAX.string(element, kAXRoleAttribute) ?? ""
        if HandsKeys.split(key).base == "Enter", ["AXTextField", "AXComboBox", "AXSearchField"].contains(role) { return nil }
        let selected = HandsAX.string(element, kAXSelectedTextAttribute) ?? ""
        let range = Self.selectionRange(element)
        guard !selected.isEmpty || (range?.length ?? 0) > 0 else { return nil }
        if let selection, CFEqual(selection.element, element), selection.range == Self.selectedRange(element) { return nil }
        let node = HandsAX.node(element)
        if verb == "type", let node {
            let bundle = HandsAX.pid(element).map(HandsWindows.bundleID) ?? ""
            let isToolbar = Self.browserToolbar(node, bundle: bundle)
            let valueLen = isToolbar ? Self.readBack(element)?.utf16.count : nil
            if Self.allowsBrowserToolbarFullSelection(
                verb: verb,
                isBrowserToolbar: isToolbar,
                selectedRange: range,
                valueLengthUTF16: valueLen,
                selectedText: selected
            ) {
                return nil
            }
        }
        let place = node.map(Self.describe) ?? "the focused field"
        return ("would_replace_selection", "The plan did not select the text in \(place). This input would replace it.")
    }

    /// Closes an open menu on purpose: AXCancel, else Escape sent to the app. Waits briefly until it is gone.
    func closeMenu(_ menu: AXUIElement, bound: Bound, stillOwned: () -> Bool = { true }) {
        let showing = {
            Self.onOwner(bound.pid) { () -> Bool in
                guard !HandsAX.isGone(menu), let size = HandsAX.size(HandsAX.attribute(menu, kAXSizeAttribute)) else { return false }
                return size.width >= 1 && size.height >= 1
            }
        }
        guard stillOwned() else { return }
        _ = Self.onOwner(bound.pid) { AXUIElementPerformAction(menu, kAXCancelAction as CFString) }
        var end = Date().addingTimeInterval(0.5)
        while showing(), Date() < end { Thread.sleep(forTimeInterval: 0.03) }
        guard showing(), canPost, let (code, flags) = HandsSynthetic.parse("Escape"),
              let down = synthetic.key(code, down: true, flags: flags),
              let up = synthetic.key(code, down: false, flags: flags),
              Self.onOwner(bound.pid, { keyboardWindow(bound) }), !HandsGuard.secureInputOn,
              stillOwned(), gate.isRunning else { return }
        post(down, pid: bound.pid)
        post(up, pid: bound.pid)
        end = Date().addingTimeInterval(0.4)
        while showing(), Date() < end { Thread.sleep(forTimeInterval: 0.03) }
    }

    /// After an Allow for an item of a menu Foveo closed to ask: opens the menu again exactly as the plan did,
    /// finds the one item with that name in it, and presses it through Accessibility, never by a point that
    /// may now hold something else. Anything different stops the step with target_changed.
    func reopenAndChoose(_ item: String, bound: Bound, opener: MenuOpener, settle: HandsSettle) -> Outcome {
        let changed = { (detail: String) in Outcome(status: "failed", stop: "target_changed", detail: detail) }
        let menusBefore = Self.onOwner(bound.pid) { visibleMenuCandidates(bound) }
        let quiet = Self.settleQuiet
        var reopened: Outcome
        var control: HandsNode?
        if let target = opener.step["target"] as? JSONObject {
            guard case .node(let found, _) = resolve(target, in: bound), found.fingerprint == opener.fingerprint else {
                return changed("The control that opened the menu is gone or changed.")
            }
            control = found
            reopened = Self.onOwner(bound.pid) {
                let action = actions(found.element).contains(kAXShowMenuAction as String) && !actions(found.element).contains(kAXPressAction as String)
                    ? kAXShowMenuAction : kAXPressAction
                return HandsAX.performActionResult(
                    found.element,
                    action as CFString,
                    timeout: 1.5,
                    abort: { [gate] in gate.isStopped }
                ).mayHaveActed ? Outcome() : Outcome(status: "failed")
            }
        } else {
            // Recheck the original right click, not the item the question just closed.
            guard let pointer = opener.pointer else { return changed("The menu opener is no longer available.") }
            pointerFrame = pointer.frame
            pointerSignature = pointer.signature
            reopened = gesture(opener.step, bound: bound, settle: settle, quiet: quiet)
        }
        if reopened.stop == "window_resized" { return reopened }
        guard reopened.status == "ok", gate.isRunning else {
            return reopened.interrupted ? reopened : changed("The menu could not be opened again.")
        }
        guard let menu = openedMenu(in: bound, before: menusBefore, control: control, timeout: 1.0) else {
            return changed("The menu did not open again.")
        }
        let want = HandsText.key(item)
        let items: [HandsNode] = Self.onOwner(bound.pid) {
            var found = [HandsNode]()
            HandsAX.walk(menu, budget: 0.3) { node, _, _ in
                if node.axRole == "AXMenuItem", HandsText.key(node.name) == want { found.append(node) }
                return found.count < 2
            }
            return found
        }
        guard items.count == 1, let chosen = items.first, !chosen.refuses else {
            closeMenu(menu, bound: bound)
            return changed(items.isEmpty ? "The menu opened again without \"\(HandsAX.clean(item, 40))\"." : "The menu opened again with more than one \"\(HandsAX.clean(item, 40))\".")
        }
        let before = Self.onOwner(bound.pid) { HandsObserved.read(pid: bound.pid, window: bound.window) }
        // A Stop that came while the menu was searched: nothing is pressed.
        guard let pressAction = Self.onOwner(bound.pid, { () -> HandsAX.ActionResult? in
            guard gate.isRunning else { return nil }
            return HandsAX.performActionResult(
                chosen.element,
                kAXPressAction as CFString,
                timeout: 1.5,
                abort: { [gate] in gate.isStopped }
            )
        }) else { return Outcome(status: "not_run", interrupted: true) }
        if pressAction.aborted { return Outcome(status: "unknown", interrupted: true) }
        let pressed = pressAction.mayHaveActed
        Self.onOwner(bound.pid) { settle.wait(quiet: quiet) }
        let after = Self.onOwner(bound.pid) { HandsObserved.read(pid: bound.pid, window: bound.window) }
        guard pressed || Self.onOwner(bound.pid, { HandsAX.isGone(chosen.element) }) else { return Outcome(status: "failed", stop: "step_failed") }
        var out = Outcome.read(HandsObserved.menuEvidence(before: before, after: after), otherwise: "unverified")
        out.hit = ["role": "menuitem", "name": HandsAX.cap(chosen.name)]
        return out
    }
}
