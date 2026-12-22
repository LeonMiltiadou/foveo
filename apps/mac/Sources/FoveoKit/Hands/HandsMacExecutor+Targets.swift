import AppKit
import ApplicationServices

extension HandsMacExecutor {
    /// Where a scroll is the person taking over: the bound window, its palettes and sheets, and Foveo's own
    /// windows (the pill among them). Global points, top-left origin.
    func scrollZones(_ bound: Bound) -> [CGRect] {
        let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        let own = companions(bound).union([bound.id])
        return rows.compactMap { row in
            guard let id = (row[kCGWindowNumber as String] as? Int).map(CGWindowID.init),
                  let bounds = (row[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }) else { return nil }
            let owner = (row[kCGWindowOwnerPID as String] as? Int).map(pid_t.init)
            return own.contains(id) || owner == getpid() ? bounds : nil
        }
    }

    /// Same-app windows whose elements a plan bound to this window may use: palettes, sheets and popovers,
    /// never another document or dialog window of the app.
    func companions(_ bound: Bound) -> Set<CGWindowID> {
        let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        let subroles = Self.onOwner(bound.pid) { HandsWindows.subroles(bound.pid) }
        let sheets = Self.onOwner(bound.pid) { HandsWindows.sheetIDs(of: bound.window, pid: bound.pid, rows: rows) }
        let attachedID: Set<CGWindowID> = bound.attachedSheet?.windowID.map { $0 == bound.id ? [] : [$0] } ?? []
        return HandsWindows.companions(of: bound.id, pid: bound.pid, rows: rows, subroles: subroles)
            .filter { bound.pid != getpid() || HandsGuard.isOwnAllowed($0) }
            .union(sheets)
            .union(attachedID)
    }

    /// A ref's element is in this window (a sheet attached to it included: macOS gives a sheet a window
    /// number of its own), or one of its companions.
    /// A window number that cannot be read proves nothing: then only the element's place in the tree counts.
    func belongs(_ element: AXUIElement, to bound: Bound) -> Bool {
        if let panel = bound.panel, CFEqual(element, panel.field) { return panel.current(bound) }
        if let attached = bound.attachedSheet, attached.owns(element, in: bound) { return true }
        if let match = isFinderEditor(element, in: bound) { return match }
        let window = HandsAX.windowID(element)
        if window == bound.id { return true }
        guard HandsAX.pid(element) == bound.pid else { return false }
        if HandsAX.isInside(element, bound.window) { return true }
        // An item of a menu that opened over this window (never another window's menu).
        if menusNow(bound).contains(where: { HandsAX.isInside(element, $0) }) { return true }
        guard let window else { return palettesNow(bound).contains { HandsAX.isInside(element, $0.element) } }
        return HandsWindows.sheetIDs(of: bound.window, pid: bound.pid).contains(window) || companions(bound).contains(window)
    }

    /// Every control in the window (and its palettes) with this fingerprint, for a ref whose element the app
    /// rebuilt. A search cut short cannot show a match is the only one, so it finds nothing (the ref is stale).
    private func relocateNow(_ fingerprint: String, in bound: Bound) -> [HandsNode] {
        var found = [HandsNode]()
        var partial = false
        var seen = Set<HandsRefs.AXElementKey>()
        let extraSheet = bound.attachedSheet.map { [$0.sheet] } ?? []
        for root in extraSheet + [bound.window] + palettesNow(bound).map(\.element) + menusNow(bound) {
            partial = HandsAX.walk(root, budget: 0.3) { node, _, _ in
                guard seen.insert(HandsRefs.AXElementKey(element: node.element)).inserted else { return false }
                if node.fingerprint == fingerprint { found.append(node) }
                return found.count < 2
            } || partial
            if found.count > 1 { break }
        }
        return partial && found.count < 2 ? [] : found
    }

    /// A ref from an earlier look, found again by identity if the app rebuilt its element. On the owner thread.
    /// A ref, as a target, `within` or a look's `scope`: only ever a control of this window, its sheets,
    /// palettes or the menu open over it. One from another window is stale here.
    /// `rebound` hears the ref's current form when a ref from a look already let go still names the same control.
    func resolveRefNow(_ ref: String, in bound: Bound, rebound: ((String) -> Void)? = nil) -> Result<HandsNode, HandsRefs.Failure> {
        let found = refsLock.withLock { refs.resolve(ref, relocate: { self.relocateNow($0, in: bound) }, rebound: rebound) }
        if case .success(let node) = found, !belongs(node.element, to: bound) { return .failure(.staleRef) }
        return found
    }

    // MARK: Resolving targets at the moment a step runs

    enum Resolved {
        /// The control, and its ref now (for a ref from a look already let go, its current form).
        case node(HandsNode, ref: String)
        case failed(String, candidates: [String])
    }

    func searchesOffscreen(_ step: JSONObject, in bound: Bound) -> Bool {
        let verb = step.string("do")
        if verb == "scroll" { return step["by"] == nil }
        return Self.webBrowsers.contains(bound.bundle) && ["fill", "type", "select_text", "focus"].contains(verb)
    }

    func resolve(_ target: JSONObject, in bound: Bound, includeOffscreen: Bool = false) -> Resolved {
        Self.onOwner(bound.pid) { resolveNow(target, in: bound, includeOffscreen: includeOffscreen) }
    }

    /// The roots a name, value or text target is looked for in: an open menu first (it is on top), then the
    /// window and its floating palettes, or only inside `within`.
    private func rootsNow(_ target: JSONObject, in bound: Bound) -> Result<[AXUIElement], HandsRefs.Failure> {
        guard let within = target["within"] as? String else {
            let extraSheet = bound.attachedSheet.map { [$0.sheet] } ?? []
            return .success(menusNow(bound) + extraSheet + [bound.window] + palettesNow(bound).map(\.element))
        }
        return resolveRefNow(within, in: bound).map { [$0.element] }
    }

    func resolveNow(_ target: JSONObject, in bound: Bound, includeOffscreen: Bool = false) -> Resolved {
        if let ref = target["ref"] as? String {
            var now: String?
            switch resolveRefNow(ref, in: bound, rebound: { now = $0 }) {
            case .success(let node): return .node(node, ref: now ?? ref)
            case .failure(let failure): return .failed(failure.rawValue, candidates: [])
            }
        }
        let roots: [AXUIElement]
        switch rootsNow(target, in: bound) {
        case .success(let found): roots = found
        case .failure(let failure): return .failed(failure.rawValue, candidates: [])
        }
        guard let grade = HandsTargets.grader(target) else { return .failed("not_found", candidates: []) }
        var exact = [HandsNode](), partial = [HandsNode]()
        var questions = [HandsRefs.AXElementKey: [HandsNode]]()
        // An open menu can show up both on its own and inside the window it opened over: each element once.
        var seen = Set<HandsRefs.AXElementKey>()
        if target["role"] != nil {
            for root in roots {
                let incomplete = HandsAX.walk(root, budget: 0.4, includeOffscreen: includeOffscreen, searchRows: includeOffscreen) { node, _, parents in
                    let key = HandsRefs.AXElementKey(element: node.element)
                    guard seen.insert(key).inserted else { return false }
                    if node.role == "radio" { questions[key] = parents }
                    switch grade(node) {
                    case .exact: exact.append(node)
                    case .partial: partial.append(node)
                    case nil: break
                    }
                    return true
                }
                if includeOffscreen, incomplete { return .failed("not_visible", candidates: []) }
            }
        } else {
            var matches = [(HandsNode, [HandsNode])]()
            for root in roots {
                let incomplete = HandsAX.walk(root, budget: 0.4, includeOffscreen: includeOffscreen, searchRows: includeOffscreen) { node, _, parents in
                    guard seen.insert(HandsRefs.AXElementKey(element: node.element)).inserted else { return false }
                    if grade(node) != nil, !node.repeatsListLabel(in: parents) { matches.append((node, parents)) }
                    return true
                }
                if includeOffscreen, incomplete { return .failed("not_visible", candidates: []) }
            }
            // Keep the deepest matches, lifted to the control that holds them.
            for (node, parents) in matches {
                if matches.contains(where: { $0.1.contains { CFEqual($0.element, node.element) } }) && !HandsAX.interactive.contains(node.role) { continue }
                let lifted = HandsAX.interactive.contains(node.role) ? node : parents.reversed().first { HandsAX.interactive.contains($0.role) } ?? node
                if lifted.role == "radio" { questions[.init(element: lifted.element)] = parents }
                if !exact.contains(where: { CFEqual($0.element, lifted.element) }) { exact.append(lifted) }
            }
            if let nth = target["nth"] as? Int {
                guard nth < exact.count else { return .failed("not_found", candidates: []) }
                let node = exact[nth]
                return .node(node, ref: refsLock.withLock { refs.register(node) })
            }
        }
        let found = exact.isEmpty ? partial : exact
        if found.count == 1 { return .node(found[0], ref: refsLock.withLock { refs.register(found[0]) }) }
        if found.isEmpty { return .failed("not_found", candidates: []) }
        let candidates = found.prefix(8).map { node in
            let ref = refsLock.withLock { refs.register(node) }
            let parents = questions[.init(element: node.element)] ?? []
            return line(node, ref: ref) + Self.questionLabel(node, parents: parents)
        }
        return .failed("ambiguous_target", candidates: candidates)
    }

    /// What a step that found nothing wanted, and up to 5 controls near it with fresh refs: items of an open menu
    /// or sheet first. On the owner thread.
    func nearNow(_ target: JSONObject, in bound: Bound) -> (wanted: JSONObject?, near: [JSONObject]) {
        let wanted = HandsTargets.wanted(target)
        guard let want = (target["name"] ?? target["value"] ?? target["text"]) as? String,
              case .success(let roots) = rootsNow(target, in: bound) else { return (wanted, []) }
        let role = target["role"] as? String
        let byValue = target["value"] != nil
        let hideStrips = role != "tab" && (Self.webBrowsers.contains(bound.bundle) || isChromium(bound.pid))
        let menus = menusNow(bound)
        var ranked = [(rank: Int, gap: Int, order: Int, node: HandsNode)]()
        var seen = Set<HandsRefs.AXElementKey>()
        var strips = Set<HandsRefs.AXElementKey>()
        for root in roots {
            let inMenu = menus.contains { CFEqual($0, root) }
            HandsAX.walk(root, budget: 0.3, searchRows: true) { node, _, parents in
                let key = HandsRefs.AXElementKey(element: node.element)
                guard seen.insert(key).inserted else { return false }
                if (node.role == "tab" || node.describedAsTab) && role != "tab" { return false }
                // A failed step must not suggest private titles from a sidebar
                // of plain buttons. Safari can nest the page inside the strip.
                if hideStrips, node.axRole != "AXWebArea", !parents.contains(where: { $0.axRole == "AXWebArea" }),
                   Self.browserStrip(node) || parents.last.map({ strips.contains(.init(element: $0.element)) }) == true {
                    strips.insert(key)
                    return true
                }
                guard HandsAX.interactive.contains(node.role), !node.secure,
                      role == node.role || !node.repeatsListLabel(in: parents) else { return true }
                let onTop = inMenu || parents.contains { Self.overlayRoles.contains($0.axRole) }
                let said = byValue ? node.valueText ?? "" : node.name
                if let rank = HandsTargets.nearRank(wantRole: role, want: want, role: node.role, name: said, onTop: onTop) {
                    ranked.append((rank, HandsTargets.neighbourGap(want, said), ranked.count, node))
                }
                return true
            }
        }
        let best = ranked.sorted { ($0.rank, $0.gap, $0.order) < ($1.rank, $1.gap, $1.order) }.prefix(5)
        let near: [JSONObject] = refsLock.withLock {
            best.map { item in
                var entry: JSONObject = ["ref": refs.register(item.node)]
                if !item.node.role.isEmpty { entry["role"] = item.node.role }
                if !item.node.name.isEmpty { entry["name"] = String(item.node.name.prefix(200)) }
                return entry
            }
        }
        return (wanted, near)
    }

    /// A ref whose control is still there under a new name: "e4 is now button 'Clear' [g8:e4]". On the owner thread.
    func renamedNow(_ ref: String, in bound: Bound) -> String? {
        guard let number = HandsRefs.number(ref),
              let node = refsLock.withLock({ refs.current(ref) }), belongs(node.element, to: bound) else { return nil }
        let now = refsLock.withLock { refs.register(node) }
        let name = node.name.isEmpty ? "" : " '\(HandsAX.clean(node.name, 60).replacingOccurrences(of: "'", with: "’"))'"
        return "e\(number) is now \(node.role.isEmpty ? "element" : node.role)\(name) [\(now)]"
    }

    /// What a plan that stopped early says about the window by default: a header, then where the failed control
    /// sits (two levels of ancestors and up to 6 controls either side), or the near list. At most 1,200 characters.
    func compactContextNow(_ bound: Bound, node: HandsNode?, ref: String?, near: [JSONObject]) -> String {
        let limit = 1200
        // Nothing to look around (a ref no look gave, a step with no target) and nothing near: a short outline,
        // so the agent still has fresh refs to carry on with.
        // Only ever this window: a ref from another window says nothing about it.
        let (refElement, refParent) = ref.map { r in refsLock.withLock { (refs.current(r)?.element, refs.parent(r)) } } ?? (nil, nil)
        let ownElement = refElement.flatMap { belongs($0, to: bound) ? $0 : nil }
        let ownParent = refParent.flatMap { belongs($0, to: bound) ? $0 : nil }
        let placed = node != nil || ownElement != nil || ownParent != nil
        // The neighbours of a stale browser ref may be unrelated tabs.
        // Use the same privacy folding as an ordinary look.
        if (!placed && near.isEmpty) || Self.webBrowsers.contains(bound.bundle) || isChromium(bound.pid) {
            let text = outlineNow(bound, scope: nil, find: nil, full: false, maxChars: limit).text
            return text.count <= limit ? text : String(text.prefix(limit))
        }
        let title = HandsAX.clean(HandsAX.string(bound.window, kAXTitleAttribute) ?? bound.title, 60)
        var controls = 0
        HandsAX.walk(bound.window, budget: 0.2) { node, _, _ in
            if HandsAX.interactive.contains(node.role) { controls += 1 }
            return true
        }
        var lines = ["window '\(title)' (\(bound.app)), \(controls) controls; full outline: hands_look"]
        refsLock.lock()
        defer { refsLock.unlock() }
        // Where to look around: the control itself, or where a gone ref's control last was.
        let element = node?.element ?? ownElement
        let parent: AXUIElement? = element.flatMap { HandsAX.attribute($0, kAXParentAttribute).map { $0 as! AXUIElement } } ?? ownParent
        // The parent too must be this window's (a window's own parent is the app, which holds every window).
        if let parent, !HandsAX.isGone(parent), belongs(parent, to: bound) {
            var chain = [String]()
            var up: AXUIElement? = parent
            for _ in 0..<2 {
                guard let current = up, let read = HandsAX.node(current), read.axRole != "AXApplication" else { break }
                chain.append("\(read.role.isEmpty ? "element" : read.role)\(read.name.isEmpty ? "" : " '\(HandsAX.clean(read.name, 40))'")")
                up = HandsAX.attribute(current, kAXParentAttribute).map { $0 as! AXUIElement }
            }
            if !chain.isEmpty { lines.append("in " + chain.joined(separator: " < ")) }
            let siblings = (HandsAX.attribute(parent, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(400)
            let at = element.flatMap { mine in siblings.firstIndex { CFEqual($0, mine) } } ?? siblings.startIndex
            let from = max(siblings.startIndex, at - 6), to = min(siblings.endIndex, at + 7)
            for sibling in siblings[from..<to] {
                guard let read = HandsAX.node(sibling) else { continue }
                let mark = element.map { CFEqual($0, sibling) } == true ? "> " : "  "
                lines.append(mark + line(read, ref: refs.register(read)))
            }
        } else if !near.isEmpty {
            lines.append("near:")
            for entry in near {
                let name = (entry["name"] as? String).map { " \"\(HandsAX.clean($0, 60))\"" } ?? ""
                lines.append("  \(entry["role"] as? String ?? "element")\(name) [\(entry["ref"] as? String ?? "")]")
            }
        }
        var out = [String]()
        var chars = 0
        for text in lines {
            guard chars + text.count + 1 <= limit else { break }
            chars += text.count + 1
            out.append(text)
        }
        return out.joined(separator: "\n")
    }

    /// At least one control matches, by the same normalized reading a person gives the text (case, direction
    /// marks and spacing aside). A wait or check asks whether something is there, so two matches (the label
    /// "Customer name:" and the field "Customer name") are there, never ambiguous; gone means none at all.
    /// Whether a wait's or check's target is there now: present, absent, or unknown when the search was cut short
    /// (or its `within` scope is gone), which is never taken for absent.
    enum Presence { case present, absent, unknown }

    func presence(_ target: JSONObject, _ bound: Bound) -> Presence {
        Self.onOwner(bound.pid) { presenceNow(target, bound) }
    }

    func presenceNow(_ target: JSONObject, _ bound: Bound) -> Presence {
        if let ref = target["ref"] as? String {
            if let panel = bound.panel, refsLock.withLock({ refs.names(ref, panel.field) }) {
                // A child sheet can take keyboard focus without removing the
                // original editor. Do not turn a failed AX read into absence.
                if panel.dismissed(bound) { return .absent }
                guard panel.attached(bound), case .success = refsLock.withLock({ refs.resolve(ref) }) else { return .unknown }
                return .present
            }
            if case .success = resolveRefNow(ref, in: bound) { return .present }
            return .absent
        }
        // A target that can match nothing (an invalid regex) can never prove something gone.
        guard let matches = Self.presence(target) else { return .unknown }
        guard case .success(let roots) = rootsNow(target, in: bound) else { return .unknown }
        let need = (target["nth"] as? Int ?? 0) + 1
        let undecided = HandsTargets.undecided(target)
        var count = 0
        var cut = false
        var seen = Set<HandsRefs.AXElementKey>()
        for root in roots where count < need {
            let partial = HandsAX.walk(root, budget: 0.4) { node, _, _ in
                guard seen.insert(.init(element: node.element)).inserted else { return false }
                if matches(node) {
                    count += 1
                } else if undecided?(node) == true {
                    // A regex that could not read all of this control's text: it may be the one, so not gone.
                    cut = true
                }
                return count < need
            }
            cut = cut || partial
        }
        if count >= need { return .present }
        return cut ? .unknown : .absent
    }

    /// What counts as there for a wait or check: a role and name, or text in a name or value, read the way a
    /// person reads it. Nil for an empty name or text, which matches nothing.
    static func presence(_ target: JSONObject) -> ((HandsNode) -> Bool)? {
        guard let grade = HandsTargets.grader(target) else { return nil }
        return { grade($0) != nil }
    }
}
