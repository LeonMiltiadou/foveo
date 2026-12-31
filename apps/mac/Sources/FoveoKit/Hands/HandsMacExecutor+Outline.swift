import AppKit
import ApplicationServices

extension HandsMacExecutor {
    // MARK: Look

    struct Outline {
        var text: String
        var partial: Bool
        var size: CGSize?
        /// A text value was cut short somewhere in it.
        var truncated = false
        var candidates = [HandsVision.Candidate]()
    }

    /// How long a text value may run in a line: compact keeps outlines small, full shows far more.
    static func valueLimit(full: Bool) -> Int { full ? 2000 : 200 }

    /// Static text worth a line in a compact look (a calculator's display, a status readout), at most this many.
    static let compactTexts = 30

    /// A radio's label is often just Yes or No. Name its enclosing
    /// question without reading sibling values or changing the selector.
    static func questionLabel(_ node: HandsNode, parents: [HandsNode]) -> String {
        guard node.role == "radio" else { return "" }
        for group in parents.reversed().prefix(8) {
            if ["AXWebArea", "AXWindow", "AXSheet"].contains(group.axRole) { break }
            guard group.role == "group", !group.secure, !group.name.isEmpty, group.name != node.name else { continue }
            let role = HandsAX.string(group.element, "AXARIARole") ?? ""
            if group.axRole == "AXRadioGroup" || role == "radiogroup" || role == "group" ||
               (group.axRole == "AXGroup" && group.children.count > 1) {
                return " in group \"\(HandsAX.escaped(HandsAX.clean(group.name, 80)))\""
            }
        }
        return ""
    }

    /// One line of the outline. `focused`: this is the app's focused element (only that one, whatever the
    /// others report). `truncated` turns true when a value was cut.
    /// `place`: an unnamed text or combo box shows where it sits instead ("(unnamed, in toolbar 'Format')").
    func line(_ node: HandsNode, ref: String, focused: Bool = false, full: Bool = false, place: String? = nil,
              parents: [HandsNode] = [], adjacentToPathField: Bool = false, truncated: inout Bool) -> String {
        let limit = Self.valueLimit(full: full)
        let value = node.secure ? nil : node.valueText.flatMap { $0.isEmpty ? nil : $0 }
        let effectiveName = HandsAX.normalizedButtonLabel(
            axRole: node.axRole,
            subrole: node.subrole,
            name: node.name,
            identifier: node.identifier,
            ancestors: parents.reversed().map { ($0.axRole, $0.subrole) },
            adjacentToPathField: adjacentToPathField
        )
        // Static text named by its own text shows that text once, at the value's length.
        let textOnly = node.role == "text" && value.map { HandsAX.clean($0) == effectiveName } == true
        let shownName: (text: String, cut: Bool) = textOnly ? HandsAX.cutLines(value ?? "", limit) : (HandsAX.escaped(HandsAX.cut(effectiveName, 80).text), false)
        var text = "\(node.role.isEmpty ? "element" : node.role)\(shownName.text.isEmpty ? "" : " \"\(shownName.text)\"")"
        if shownName.text.isEmpty, let place { text += " (unnamed, in \(HandsAX.escaped(place)))" }
        text += " [\(ref)]"
        if shownName.cut { text += " truncated"; truncated = true }
        if node.secure { return text + " (secure field: value hidden, Foveo will not type here)" }
        if let checked = node.checked { text += checked ? " checked" : " unchecked" }
        else if !textOnly, ["textbox", "searchbox", "combobox", "slider", "spinbutton", "date", "text"].contains(node.role), let value {
            // Line breaks show as a literal \n, so a multi-line field reads as one line here.
            let shown = HandsAX.cutLines(value, limit)
            text += " value=\"\(shown.text)\""
            if shown.cut { text += " truncated"; truncated = true }
        }
        if node.selected { text += " selected" }
        if node.refuses { text += " disabled" }
        if focused { text += " focused" }
        return text
    }

    /// A line for a candidate list, where nothing is cut that matters.
    func line(_ node: HandsNode, ref: String) -> String {
        var cut = false
        return line(node, ref: ref, truncated: &cut)
    }

    func outline(_ bound: Bound, scope: AXUIElement? = nil, find: String? = nil, match: HandsText.Mode = .contains, full: Bool = false,
                         maxChars: Int = 4800, visual: Bool = false) -> Outline {
        Self.onOwner(bound.pid) { outlineNow(bound, scope: scope, find: find, match: match, full: full, maxChars: maxChars, visual: visual) }
    }

    /// Sheets and popovers open over the content: shown as their own sections, first, never tangled with
    /// the document behind them.
    static let overlayRoles: Set<String> = ["AXSheet", "AXPopover"]

    /// The window's size in points, as Accessibility reports it.
    private func sizeNow(_ bound: Bound) -> CGSize? { HandsAX.size(HandsAX.attribute(bound.window, kAXSizeAttribute)) }

    /// What one outline is being built with: the app's focused element, and how much static text is in.
    private final class OutlineState {
        let focused: AXUIElement?
        var listedFocus = false
        var pageReady = false
        var visibleSubset = false
        var windowOrigin: CGPoint?
        let browser: Bool
        var scoped = false
        var visual = false
        let match: HandsText.Mode
        var texts = 0
        var truncated = false
        var candidates = [HandsVision.Candidate]()
        /// Controls listed (a look's header counts them).
        var controls = 0
        var sawTableOrCell = false
        init(focused: AXUIElement?, browser: Bool = false, match: HandsText.Mode = .contains) {
            self.focused = focused
            self.browser = browser
            self.match = match
        }
    }

    /// Concise 1-line guidance when Apple Numbers exposes no AXCell/AXTable rows on its custom iWork canvas.
    static let numbersCanvasHint =
        "(Numbers spreadsheet cells are drawn on a custom canvas and not exposed to Accessibility. Use image: true to read cell values, or select a cell and press '=' to inspect its formula box.)"

    static func shouldAppendNumbersCanvasHint(bundle: String, scoped: Bool, hasFind: Bool, sawTableOrCell: Bool) -> Bool {
        bundle == "com.apple.iWork.Numbers" && !scoped && !hasFind && !sawTableOrCell
    }

    /// Group-like roles an unnamed field is placed by: "(unnamed, in toolbar 'Format')".
    static let placeRoles: Set<String> = ["toolbar", "group", "dialog", "tablist", "list", "table", "tree", "menu"]

    /// Where an unnamed text or combo box sits: its nearest named group-like ancestor.
    static func place(_ parents: [HandsNode]) -> String? {
        parents.reversed().first { placeRoles.contains($0.role) && !$0.name.isEmpty }.map { "\($0.role) '\(HandsAX.clean($0.name, 40))'" }
    }

    /// A sidebar: a source list, or a list, outline or table that calls itself one.
    static func isSidebar(_ node: HandsNode) -> Bool {
        node.subrole == "AXSourceList" || (["list", "tree", "table"].contains(node.role)
            && (node.identifier + " " + node.name).lowercased().contains("sidebar"))
    }

    /// Web browsers on the Mac (Safari, Firefox and the Chromium family): their tab strips name every open page.
    static let webBrowsers: Set<String> = HandsWindows.browsers.union([
        "com.apple.Safari", "com.apple.SafariTechnologyPreview", "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly", "com.kagi.kagimacOS", "app.zen-browser.zen",
    ])

    /// Safari can put the document inside AXTabGroup and its buttons outside.
    /// Keep walking to the document, but never print the strip's labels by default.
    static func browserStrip(_ node: HandsNode) -> Bool {
        if node.role == "tablist" { return true }
        guard ["group", "list", "toolbar", "tree", "table", ""].contains(node.role) else { return false }
        let hint = (node.identifier + " " + node.name + " " + node.said).lowercased().filter(\.isLetter)
        return ["tabstrip", "tabbar", "tablist", "pinnedtabs", "pinnedtabgroup"].contains(where: { hint.contains($0) })
            || ["tabs", "pinned", "pins"].contains(node.name.lowercased())
    }

    /// Under a `find:` query on a browser window, inactive/pinned/background tabs stay hidden from
    /// short probes and value/child searches; only an explicit tab-title search (>= 3 chars matching
    /// the tab's own name) may reveal a specific tab without exposing any other tab.
    static func allowsInactiveBrowserTabInFind(want: String, tabName: String, match: HandsText.Mode) -> Bool {
        let normalized = HandsText.normalize(want)
        guard normalized.count >= 3 else { return false }
        return HandsText.matches(tabName, want, mode: match)
    }

    /// The tabs in a tab strip (a tablist, or a group of tab buttons), one level of grouping deep, and the title
    /// of the active one. Nil when it holds no tabs.
    private func tabStrip(_ node: HandsNode) -> (count: Int, active: String?)? {
        var count = 0
        var active: String?
        func visit(_ element: AXUIElement, depth: Int) {
            guard let child = HandsAX.node(element) else { return }
            if child.role == "tab" {
                count += 1
                if child.selected, active == nil { active = child.name }
            } else if depth < 1, ["AXGroup", "AXScrollArea", "AXList"].contains(child.axRole) {
                child.children.prefix(300).forEach { visit($0, depth: depth + 1) }
            }
        }
        node.children.prefix(300).forEach { visit($0, depth: 0) }
        return count > 0 ? (count, active) : nil
    }

    /// The outline's lines for one subtree, each indented under its nearest listed ancestor. `skip` leaves a
    /// node and everything under it out (it is shown elsewhere).
    private func lines(_ root: AXUIElement, want: String?, full: Bool, budget: TimeInterval, state: OutlineState,
                       prioritizing focus: AXUIElement? = nil, skip: (HandsNode, Int) -> Bool = { _, _ in false }) -> (lines: [String], partial: Bool) {
        /// Each listed line, with what a compact look needs to leave it out.
        struct Entry { let text: String; let key: HandsRefs.AXElementKey; let droppable: Bool }
        var entries = [Entry]()
        var depthOf = [HandsRefs.AXElementKey: Int]()
        /// Controls with something named or valued under them.
        var namedBelow = Set<HandsRefs.AXElementKey>()
        let compact = want == nil && !full
        var seen = Set<HandsRefs.AXElementKey>()
        let hideTabs = state.browser && want == nil && !state.scoped
        var strips = [HandsRefs.AXElementKey: HandsNode]()
        struct TabSummary {
            let root: HandsNode
            var tabs = 0
            var otherItems = 0
            var selected = [String]()
        }
        var summaries = [TabSummary]()
        var stripIndex = [HandsRefs.AXElementKey: Int]()
        let expand = state.browser && (full || want != nil)
        let partial = HandsAX.walk(root, budget: budget, includeOffscreen: expand, searchRows: want != nil,
                                   prioritizing: focus) { node, depth, parents in
            if skip(node, depth) || !seen.insert(HandsRefs.AXElementKey(element: node.element)).inserted { return false }
            if ["AXCell", "AXTable", "AXRow"].contains(node.axRole) || ["cell", "table"].contains(node.role) {
                state.sawTableOrCell = true
            }
            if node.axRole == "AXWebArea", !node.children.isEmpty,
               HandsAX.attribute(node.element, "AXLoaded") as? Bool != false { state.pageReady = true }
            if state.browser, node.visibleSubset { state.visibleSubset = true }
            let page = parents.contains { $0.axRole == "AXWebArea" }
            // Never walk into a hidden or zero-size top-level AXWebArea belonging to a background tab.
            if state.browser, !page, node.axRole == "AXWebArea" {
                let hidden = HandsAX.attribute(node.element, "AXHidden") as? Bool == true
                let emptyFrame = node.frame.map { $0.width < 1 || $0.height < 1 } ?? false
                if hidden || emptyFrame { return false }
            }
            if state.browser, !page, node.axRole != "AXWebArea" {
                if Self.browserStrip(node) {
                    strips[HandsRefs.AXElementKey(element: node.element)] = node
                    if hideTabs { return true }
                }
                let strip = parents.reversed().lazy.compactMap { strips[HandsRefs.AXElementKey(element: $0.element)] }.first
                let isTabItem = node.role == "tab" || node.describedAsTab
                if hideTabs {
                    // Some sidebars expose pinned pages as plain buttons or rows.
                    if isTabItem || (strip != nil && ["button", "radio", "row"].contains(node.role)) {
                        let owner = strip ?? parents.last ?? node
                        let key = HandsRefs.AXElementKey(element: owner.element)
                        let index = stripIndex[key] ?? summaries.count
                        if index == summaries.count {
                            summaries.append(TabSummary(root: owner))
                            stripIndex[key] = index
                        }
                        if isTabItem {
                            summaries[index].tabs += 1
                            if node.selected { summaries[index].selected.append(node.name) }
                        } else {
                            summaries[index].otherItems += 1
                        }
                        return false
                    }
                    if strip != nil { return true }
                } else if let want {
                    // Never leak inactive/pinned/background tab titles via strip containers,
                    // child buttons/tooltips, value matches, or short probes during `find:`.
                    if isTabItem && !node.selected {
                        if node.frame.map({ $0.width < 1 || $0.height < 1 }) != true,
                           Self.allowsInactiveBrowserTabInFind(want: want, tabName: node.name, match: state.match) {
                            let ref = refs.register(node, parent: parents.last?.element)
                            let text = "  " + line(node, ref: ref, focused: false, full: full, parents: parents, truncated: &state.truncated)
                            entries.append(Entry(text: text, key: HandsRefs.AXElementKey(element: node.element), droppable: false))
                            state.controls += 1
                        }
                        return false
                    }
                    if strip != nil && ["button", "radio", "row"].contains(node.role) && !node.selected {
                        if node.subrole != "AXCloseButton",
                           node.frame.map({ $0.width < 1 || $0.height < 1 }) != true,
                           Self.allowsInactiveBrowserTabInFind(want: want, tabName: node.name, match: state.match) {
                            let ref = refs.register(node, parent: parents.last?.element)
                            let text = "  " + line(node, ref: ref, focused: false, full: full, parents: parents, truncated: &state.truncated)
                            entries.append(Entry(text: text, key: HandsRefs.AXElementKey(element: node.element), droppable: false))
                            state.controls += 1
                        }
                        return false
                    }
                    if Self.browserStrip(node) || (strip != nil && ["tablist", "group", "toolbar", "list"].contains(node.role)) {
                        return true
                    }
                }
            }
            if node.repeatsListLabel(in: parents), !node.secure { return true }
            if compact, !node.name.isEmpty || !(node.valueText ?? "").isEmpty {
                for parent in parents { namedBelow.insert(HandsRefs.AXElementKey(element: parent.element)) }
            }
            // A long tab strip: one line, unless the look is scoped to it or finds a tab by name.
            if !state.browser, want == nil, depth > 0, node.role == "tablist" || (node.children.count > 6 && ["group", "list", "toolbar"].contains(node.role)),
               let strip = tabStrip(node), strip.count > 20 {
                let level = parents.reversed().lazy.compactMap { depthOf[HandsRefs.AXElementKey(element: $0.element)] }.first.map { $0 + 1 } ?? 0
                let active = strip.active.map { HandsAX.clean($0, 60).replacingOccurrences(of: "'", with: "’").replacingOccurrences(of: "\"", with: "’") }
                let text = String(repeating: "  ", count: min(level, 8) + 1)
                    + "tablist \"Tabs\" (\(strip.count) tabs\(active.map { "; active: '\($0)'" } ?? "")) [\(refs.register(node, parent: parents.last?.element))]"
                entries.append(Entry(text: text, key: HandsRefs.AXElementKey(element: node.element), droppable: false))
                return false
            }
            // Chromium exposes a canvas as an image. Keep a usable unnamed
            // surface in the outline without guessing its contents or taking pixels.
            let surface = node.role == "img" && page
                && (node.frame.map { $0.width >= 1 && $0.height >= 1 } ?? false)
            let interactive = HandsAX.interactive.contains(node.role)
            let focused = state.focused.map { CFEqual($0, node.element) } ?? false
            var include: Bool
            if let want {
                include = !want.isEmpty && (HandsText.matches(node.name, want, mode: state.match)
                                            || HandsText.matches(node.valueText ?? "", want, mode: state.match))
            } else {
                include = interactive || surface || node.secure || (HandsAX.context.contains(node.role) && !node.name.isEmpty && node.role != "window")
                if full, !include { include = !node.name.isEmpty && ["text", "img", "heading"].contains(node.role) }
                // Live static text (a calculator's display, a status line) in a compact look too, unless it only
                // labels the control it sits in, and only so much of it.
                if !full, !include, node.role == "text", !(node.valueText ?? node.name).isEmpty,
                   !parents.contains(where: { HandsAX.interactive.contains($0.role) }), state.texts < Self.compactTexts {
                    include = true
                    state.texts += 1
                }
            }
            if node.frame.map({ $0.width < 1 || $0.height < 1 }) == true, !focused { include = false }
            guard include else { return true }
            if focused { state.listedFocus = true }
            let level = want != nil ? 0 : (parents.reversed().lazy.compactMap { depthOf[HandsRefs.AXElementKey(element: $0.element)] }.first.map { $0 + 1 } ?? 0)
            let key = HandsRefs.AXElementKey(element: node.element)
            depthOf[key] = level
            let place = node.name.isEmpty && ["textbox", "searchbox", "combobox"].contains(node.role) ? Self.place(parents) : nil
            let ref = refs.register(node, parent: parents.last?.element)
            let candidate = state.visual && !page && node.axRole == "AXButton" && !node.secure && node.enabled
                && !settable(node.element, kAXValueAttribute)
            if candidate, let box = node.frame,
               state.candidates.count < 128, !parents.contains(where: { $0.secure || $0.axRole == "AXWebView" }) {
                state.candidates.append(.init(ref: ref, box: box, unnamed: node.name.isEmpty))
            }
            let adjacentPathClear = node.axRole == "AXButton" && node.subrole == "AXCloseButton"
                && HandsAX.hasAdjacentPathField(node.element)
            var text = String(repeating: "  ", count: min(level, 8) + 1)
                + line(node, ref: ref, focused: focused, full: full, place: place, parents: parents,
                       adjacentToPathField: adjacentPathClear, truncated: &state.truncated)
            if page && (surface || interactive), !node.secure, let frame = node.frame, let origin = state.windowOrigin {
                let values = [frame.minX - origin.x, frame.minY - origin.y, frame.width, frame.height]
                if values.allSatisfy({ $0.isFinite && abs($0) < 1_000_000 }) {
                    text += " window_pt=[" + values.map { String(Int($0.rounded())) }.joined(separator: ",") + "]"
                }
            }
            text += Self.questionLabel(node, parents: parents)
            if node.role == "button" {
                if let row = parents.last(where: { parent in
                    parent.role == "row" || ["AXTableRow", "AXLayoutRow"].contains(parent.subrole) ||
                        (page && parent.role == "group" && HandsAX.string(parent.element, "AXARIARole") == "row")
                }), !row.secure {
                    let label = row.name.isEmpty || row.name == node.name ? HandsAX.listLabel(row.children) ?? "" : row.name
                    if !label.isEmpty, label != node.name {
                        text += " in row \"\(HandsAX.escaped(HandsAX.clean(label, 50)))\""
                    }
                } else if parents.contains(where: { $0.role == "dialog" ||
                    ["AXSystemDialog", "AXApplicationAlertDialog", "AXApplicationDialog", "AXApplicationAlert"].contains($0.subrole)
                }) {
                    text += " in dialog"
                } else if node.subrole == "AXCloseButton",
                          !HandsAX.isFieldClearButton(axRole: node.axRole, subrole: node.subrole, name: node.name,
                                                      identifier: node.identifier,
                                                      ancestors: parents.reversed().map { ($0.axRole, $0.subrole) },
                                                      adjacentToPathField: adjacentPathClear) {
                    text += " (window control)"
                } else if page {
                    // Chromium can expose a layout table as nested AXGroups.
                    // Give the nearest enclosing group its own label, without
                    // treating arbitrary groups as rows or reading editor values.
                    for group in parents.reversed().prefix(4) {
                        guard group.axRole == "AXGroup" else { break }
                        guard !group.secure, group.children.count > 1 else { continue }
                        let label = HandsAX.listLabel(Array(group.children.prefix(1))) ?? group.name
                        guard !label.isEmpty, label != node.name else { continue }
                        text += " in group \"\(HandsAX.escaped(HandsAX.clean(label, 50)))\""
                        break
                    }
                }
            }
            if want != nil || surface, let frame = node.frame,
               parents.contains(where: { $0.axRole == "AXScrollArea" && $0.frame?.intersects(frame) == false }) {
                text += " offscreen"
            }
            let droppable = compact && !candidate && !surface && !node.selected && HandsLookNoise.dropped(role: node.role, name: node.name, value: node.valueText, focused: focused, checked: node.checked,
                                                              secure: node.secure, namedBelow: false, inSidebar: parents.contains(where: Self.isSidebar))
            entries.append(Entry(text: text, key: key, droppable: droppable))
            if interactive { state.controls += 1 }
            return true
        }
        // A compact look leaves out what says nothing, now that it is known what is named under each control, and
        // folds runs of identical lines.
        let tabs = summaries.map { strip in
            // Ignore auxiliary buttons (New Tab etc.) in a native strip.
            let count = strip.tabs > 0 ? strip.tabs : strip.otherItems
            let active = strip.selected.count == 1 ? "; active: '\(HandsAX.escaped(HandsAX.clean(strip.selected[0], 60)))'" : ""
            return "  tablist \"Tabs\" (\(count) tabs\(active)) [\(refs.register(strip.root))]"
        }
        let kept = tabs + entries.filter { !$0.droppable || namedBelow.contains($0.key) }.map(\.text)
        return (compact ? HandsLookNoise.collapseRuns(kept) : kept, partial)
    }

    func outlineNow(_ bound: Bound, scope: AXUIElement?, find: String?, match: HandsText.Mode = .contains, full: Bool, maxChars: Int, visual: Bool = false) -> Outline {
        refsLock.lock()
        defer { refsLock.unlock() }
        refs.nextGeneration()
        // The title as it is now: a board that went back to its gallery is no longer called by the board's name.
        let title = HandsAX.string(bound.window, kAXTitleAttribute) ?? bound.title
        var header = "window \"\(HandsAX.clean(title, 80))\" (\(bound.app)) [window:\(bound.id)]"
        if let size = sizeNow(bound) { header += " \(Int(size.width.rounded()))×\(Int(size.height.rounded())) pt" }
        if let find, HandsText.normalize(find).isEmpty {
            return Outline(text: "(nothing matches)", partial: false, size: sizeNow(bound))
        }
        let want = find
        let owner = HandsAX.focusedElement(pid: bound.pid)
        let focus = owner.flatMap { owns($0, in: bound) ? (Self.inlineEditor($0) ?? $0) : nil }
        let state = OutlineState(focused: focus, browser: Self.webBrowsers.contains(bound.bundle) || isChromium(bound.pid), match: match)
        state.scoped = scope != nil
        state.visual = visual && !state.browser
        if state.browser {
            state.windowOrigin = HandsAX.point(HandsAX.attribute(bound.window, kAXPositionAttribute)) ?? windowFrame(bound)?.origin
        }
        var overlays = [AXUIElement]()
        let menus = scope == nil ? Array(menusNow(bound).prefix(2)) : []
        // A long Finder sidebar can exhaust a compact look before the first file.
        // Prefer the owned list without changing scoped looks or selector order.
        var fileList: AXUIElement?
        if bound.bundle == "com.apple.finder", scope == nil, want == nil, !full,
           let focus, let list = HandsAX.node(focus),
           ["AXTable", "AXOutline", "AXList"].contains(list.axRole), !Self.isSidebar(list) {
            fileList = focus
        }
        let walkBudget: TimeInterval = state.browser ? (full || want != nil ? 0.6 : 0.35) : 0.25
        let main = lines(scope ?? bound.window, want: want, full: full, budget: walkBudget, state: state,
                         prioritizing: fileList) { node, depth in
            // An open menu can also sit inside the window's own tree: it is shown once, in its own section.
            if depth > 0, menus.contains(where: { CFEqual($0, node.element) }) { return true }
            guard scope == nil, depth > 0, Self.overlayRoles.contains(node.axRole) else { return false }
            overlays.append(node.element)
            return true
        }
        var partial = main.partial
        var sections = [(title: String, lines: [String])]()
        if scope == nil {
            // An open context or pop-up menu is on top of everything: first, as its own section.
            for menu in menus {
                let found = lines(menu, want: want, full: full, budget: 0.15, state: state)
                partial = partial || found.partial
                sections.append(("menu (open on top: press one of its items, or key Escape to close it)", found.lines))
            }
            for sheet in HandsAX.attribute(bound.window, "AXSheets") as? [AXUIElement] ?? [] where !overlays.contains(where: { CFEqual($0, sheet) }) {
                overlays.append(sheet)
            }
            if let attached = bound.attachedSheet, !overlays.contains(where: { CFEqual($0, attached.sheet) }) {
                overlays.insert(attached.sheet, at: 0)
            }
            // Surface nested alert sheets (such as a Save "Replace" alert) first, before their parent
            // Save/Export sheet, so alert buttons are never buried under a truncated browser.
            // Keep SavePanel's Go to Folder picker (`panel.location`) under its parent SavePanel section
            // so `panel.leadingControls()` prioritizes the focused path field first without duplication.
            var nestedOverlays = [AXUIElement]()
            for parentSheet in overlays {
                for child in HandsWindows.sheetElements(of: parentSheet)
                where !overlays.contains(where: { CFEqual($0, child) })
                    && !nestedOverlays.contains(where: { CFEqual($0, child) })
                    && bound.panel?.location.map({ CFEqual($0, child) }) != true {
                    nestedOverlays.append(child)
                }
            }
            if !nestedOverlays.isEmpty {
                overlays = nestedOverlays + overlays
            }
            for overlay in overlays.prefix(4) {
                guard let node = HandsAX.node(overlay) else { continue }
                let kind = node.axRole == "AXPopover" ? "popover" : "sheet"
                var first = [String]()
                var priority = [AXUIElement]()
                if let panel = bound.panel, CFEqual(overlay, panel.sheet), want == nil {
                    if panel.location == nil, let whereLine = SavePanel.destinationInfo(in: panel.sheet).summary {
                        first.append("  \(whereLine)")
                    }
                    priority = panel.leadingControls()
                    for item in priority {
                        guard let control = HandsAX.node(item) else { continue }
                        first.append("  " + line(control, ref: refs.register(control), focused: CFEqual(item, panel.field),
                                                 full: full, truncated: &state.truncated))
                    }
                    state.listedFocus = true
                } else if want == nil {
                    let dest = SavePanel.destinationInfo(in: overlay, requireWhereSignal: !hasPanelServiceCompanion(bound))
                    if let whereLine = dest.summary {
                        first.append("  \(whereLine)")
                    }
                    if let popup = dest.popup, let control = HandsAX.node(popup) {
                        priority.append(popup)
                        first.append("  " + line(control, ref: refs.register(control),
                                                 focused: state.focused.map { CFEqual($0, popup) } ?? false,
                                                 full: full, truncated: &state.truncated))
                    }
                }
                let found = lines(overlay, want: want, full: full, budget: 0.15, state: state) { child, _ in
                    priority.contains { CFEqual(child.element, $0) }
                        || overlays.contains { !CFEqual(overlay, $0) && CFEqual(child.element, $0) }
                }
                partial = partial || found.partial
                sections.append(("\(kind)\(node.name.isEmpty ? "" : " \"\(HandsAX.clean(node.name, 60))\"") (open on top: answer or close it before the window behind)", first + found.lines))
            }
            // The app's own floating palettes (Freeform's pen tools): their controls act on this window.
            for palette in palettesNow(bound).prefix(4) {
                let found = lines(palette.element, want: want, full: full, budget: 0.15, state: state)
                partial = partial || found.partial
                guard !found.lines.isEmpty else { continue }
                let title = palette.title.isEmpty ? "" : " \"\(HandsAX.clean(palette.title, 60))\""
                sections.append(("palette\(title) [window:\(palette.id)] (a floating tool palette of \(bound.app))", found.lines))
            }
        }
        var out = [header]
        var chars = header.count
        var more = 0
        let add = { (text: String) in
            if chars + text.count + 1 > maxChars { more += 1; return }
            chars += text.count + 1
            out.append(text)
        }
        for section in sections {
            add(section.title)
            section.lines.forEach(add)
        }
        if !sections.isEmpty { add("window content") }
        // Standalone NSOpenPanel / NSSavePanel: always surface the active Where: destination near the top
        // even when the file browser columns truncate (`partial: true`).
        if scope == nil, want == nil, overlays.isEmpty,
           (hasPanelServiceCompanion(bound) || isStandaloneFilePanel(bound)) {
            let dest = SavePanel.destinationInfo(in: bound.window)
            if let whereLine = dest.summary {
                add("  \(whereLine)")
            }
        }
        // An inline field editor can be the app's exact AX focus without being in
        // the list's visible children. Keep its own ref, even in a long outline.
        if scope == nil, !state.listedFocus, let focus = state.focused, owns(focus, in: bound),
           let editor = HandsAX.node(focus), editor.role == "textbox",
           editor.focused || isFinderEditor(focus, in: bound) == true,
           want.map({ HandsText.matches(editor.name, $0, mode: match) || HandsText.matches(editor.valueText ?? "", $0, mode: match) }) ?? true {
            add("  " + line(editor, ref: refs.register(editor), focused: true, full: full, truncated: &state.truncated))
        }
        main.lines.forEach(add)
        if more > 0 { out.append("… \(more) more (narrow with find or scope)") }
        if main.lines.isEmpty, sections.allSatisfy(\.lines.isEmpty) {
            out.append(want != nil ? "  (nothing matches)" : "  (no controls Foveo can see in this window)")
        }
        if scope == nil, (state.browser || isChromium(bound.pid)), !state.pageReady {
            partial = true
            out.append("(Page content is not ready or unavailable to Accessibility. Check again before acting on this page.)")
        } else if state.visibleSubset {
            partial = true
            out.append("(Visible controls only. Offscreen content may be missing. Try find or a full look.)")
        }
        if Self.shouldAppendNumbersCanvasHint(bundle: bound.bundle, scoped: scope != nil, hasFind: want != nil, sawTableOrCell: state.sawTableOrCell) {
            out.append(Self.numbersCanvasHint)
        }
        let rendered = out.joined(separator: "\n")
        return Outline(text: rendered, partial: partial || more > 0, size: sizeNow(bound), truncated: state.truncated,
                       candidates: state.candidates.filter { rendered.contains("[\($0.ref)]") })
    }
}
