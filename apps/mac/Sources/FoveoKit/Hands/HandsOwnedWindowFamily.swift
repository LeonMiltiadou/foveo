import AppKit
import ApplicationServices

extension HandsWindows {
    /// Non-document child window subroles of the same process that belong to the app's main
    /// document window (for example Numbers' floating formula editor, Chart picker popovers,
    /// tool palettes, and child dialogs). `AXStandardWindow` is NEVER in this set.
    static let ownedChildSubroles: Set<String> = [
        "AXFloatingWindow",
        "AXSystemFloatingWindow",
        "AXDialog",
        "AXSystemDialog",
        "AXPopover",
        "AXUnknown",
        "",
    ]

    /// One child window, sheet, popover, or verified XPC panel service companion owned by a
    /// bound parent document window.
    struct OwnedChild {
        enum ChildKind: String, Equatable {
            case attachedSheet
            case nestedSheet
            case popover
            case floatingPanel
            case panelService
        }

        let element: AXUIElement?
        let id: CGWindowID?
        let pid: pid_t
        let role: String
        let subrole: String
        let kind: ChildKind
    }

    /// Pure boundary-enforcing predicate for whether a window/sheet/popover candidate belongs to
    /// a bound parent window's `OwnedWindowFamily`.
    ///
    /// Hard boundary invariants:
    /// - NEVER includes the bound window itself (`windowID == boundID`).
    /// - NEVER includes a sibling `AXStandardWindow` of the same PID.
    /// - NEVER includes any window of an unrelated PID, except a verified
    ///   `com.apple.appkit.xpc.openAndSavePanelService` companion overlapping `boundFrame`.
    static func isOwnedChildCandidate(
        windowID: CGWindowID?,
        ownerPID: pid_t,
        ownerBundle: String,
        layer: Int,
        alpha: Double,
        bounds: CGRect?,
        role: String,
        subrole: String,
        boundID: CGWindowID,
        boundPID: pid_t,
        boundFrame: CGRect?,
        boundIsMain: Bool,
        isAttachedSheet: Bool = false,
        isPopoverOfBound: Bool = false
    ) -> Bool {
        if let windowID, windowID == boundID { return false }
        guard alpha > 0 else { return false }

        // Cross-process: ONLY a verified XPC openAndSavePanelService companion overlapping boundFrame.
        if ownerPID != boundPID {
            guard isPanelService(bundle: ownerBundle),
                  let boundFrame, !boundFrame.isEmpty,
                  let bounds, !bounds.isEmpty else { return false }
            return boundFrame.insetBy(dx: -16, dy: -16).intersects(bounds)
        }

        // Same-PID hard invariant: a sibling AXStandardWindow is NEVER an owned child.
        if subrole == "AXStandardWindow" { return false }

        // Attached sheets and popovers explicitly parented to bound always belong to bound.
        if isAttachedSheet || isPopoverOfBound { return true }

        guard (0...20).contains(layer) else { return false }
        if let bounds, (bounds.width <= 1 || bounds.height <= 1) { return false }

        // Non-standard same-PID panels/popovers/dialogs belong to bound only while bound is AXMainWindow.
        guard boundIsMain else { return false }
        return role == "AXPopover" || role == "AXSheet" || ownedChildSubroles.contains(subrole)
    }

    /// Pure focus-ownership check for `OwnedWindowFamily` transitions (used by tests and live focus guards).
    /// Allows focus on the bound window itself, any owned non-standard child (formula box, popover,
    /// floating panel), or an observed attached/nested sheet, while strictly rejecting sibling
    /// `AXStandardWindow`s, unrelated PIDs, and unexpected unobserved sheets.
    static func matchesOwnedFamilyFocus(
        activeWindowID: CGWindowID?,
        activePID: pid_t,
        activeBundle: String,
        activeRole: String,
        activeSubrole: String,
        activeLayer: Int = 0,
        activeAlpha: Double = 1.0,
        activeBounds: CGRect? = nil,
        boundID: CGWindowID,
        boundPID: pid_t,
        boundFrame: CGRect? = nil,
        boundIsMain: Bool,
        isAttachedSheet: Bool = false,
        isNestedSheet: Bool = false,
        isPopoverOfBound: Bool = false,
        allowUnobservedSheets: Bool = false
    ) -> Bool {
        if activePID == boundPID, let activeWindowID, activeWindowID == boundID {
            return true
        }
        let isSheet = isAttachedSheet || isNestedSheet || activeRole == "AXSheet"
        if isSheet && !allowUnobservedSheets {
            return false
        }
        return isOwnedChildCandidate(
            windowID: activeWindowID,
            ownerPID: activePID,
            ownerBundle: activeBundle,
            layer: activeLayer,
            alpha: activeAlpha,
            bounds: activeBounds,
            role: activeRole,
            subrole: activeSubrole,
            boundID: boundID,
            boundPID: boundPID,
            boundFrame: boundFrame,
            boundIsMain: boundIsMain,
            isAttachedSheet: isAttachedSheet || isNestedSheet,
            isPopoverOfBound: isPopoverOfBound
        )
    }

    /// Pure computation of same-PID non-standard companion window IDs (popovers, floating panels,
    /// formula boxes, attached sheets) that belong to `window` and must NOT be treated as external
    /// occlusion in `HandsWindows.cover(...)`.
    ///
    /// Hard invariants:
    /// - A sibling `AXStandardWindow` of the same PID is NEVER included.
    /// - Any window of another PID is NEVER included (`openAndSavePanelService` stays in `panelHelpers`).
    /// - Same-PID non-`AXStandardWindow` popovers/panels/sheets whose frame intersects `window`
    ///   (including popovers that extend past an edge, such as Numbers' Chart picker) are included
    ///   while `boundIsMain` is true.
    static func ownedCompanions(
        of window: CGWindowID,
        pid: pid_t,
        rows: [[String: Any]],
        subroles: [CGWindowID: String],
        boundIsMain: Bool,
        sheetIDs: Set<CGWindowID> = [],
        allowOwn: (CGWindowID) -> Bool = { _ in true }
    ) -> Set<CGWindowID> {
        let me = getpid()
        func rowBounds(_ entry: [String: Any]) -> CGRect? {
            (entry[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
        }
        let boundFrame = rows.first {
            ($0[kCGWindowNumber as String] as? Int).map(CGWindowID.init) == window
                && ($0[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid
        }.flatMap(rowBounds)

        var out = Set<CGWindowID>()
        for id in sheetIDs where id != window {
            if pid == me && !allowOwn(id) { continue }
            out.insert(id)
        }
        // Without a readable subrole map for the process, we cannot safely distinguish
        // a sibling AXStandardWindow from an unlisted popover.
        guard !subroles.isEmpty else { return out }

        for entry in rows {
            guard let id = (entry[kCGWindowNumber as String] as? Int).map(CGWindowID.init),
                  id != window,
                  let owner = (entry[kCGWindowOwnerPID as String] as? Int).map(pid_t.init),
                  owner == pid,
                  let layer = entry[kCGWindowLayer as String] as? Int, (0...20).contains(layer),
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let own = rowBounds(entry), own.width > 1, own.height > 1 else { continue }
            if pid == me && !allowOwn(id) { continue }

            if let subrole = subroles[id] {
                if subrole == "AXStandardWindow" { continue }
                if paletteSubroles.contains(subrole) || subrole == "AXPopover" {
                    out.insert(id)
                    continue
                }
                if boundIsMain, ownedChildSubroles.contains(subrole) {
                    if let boundFrame {
                        if boundFrame.intersects(own) { out.insert(id) }
                    } else {
                        out.insert(id)
                    }
                }
            } else if let boundFrame {
                if boundIsMain {
                    if boundFrame.intersects(own) { out.insert(id) }
                } else if boundFrame.insetBy(dx: -8, dy: -8).contains(own) {
                    out.insert(id)
                }
            }
        }
        return out
    }

    /// Collects the unified `OwnedWindowFamily` for a bound parent window on the owner thread:
    /// 1. Attached sheets recursively to depth 2 (e.g. Save sheet -> Go to Folder / Replace alert).
    /// 2. `AXPopover` children explicitly parented to `bound.window`.
    /// 3. Non-`AXStandardWindow` floating/dialog/popover/unknown/empty-subrole panels of the same PID
    ///    while `bound.window` is `kAXMainWindowAttribute`.
    /// 4. Verified `com.apple.appkit.xpc.openAndSavePanelService` companions overlapping `bound`.
    ///
    /// Hard invariant: never includes a sibling `AXStandardWindow` or any unrelated process window.
    static func ownedChildren(of bound: HandsMacExecutor.Bound, rows providedRows: [[String: Any]]? = nil) -> [OwnedChild] {
        let onScreenRows = providedRows ?? rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        var rowsByID = [CGWindowID: (pid: pid_t, layer: Int, alpha: Double, bounds: CGRect)]()
        for entry in onScreenRows {
            guard let id = (entry[kCGWindowNumber as String] as? Int).map(CGWindowID.init),
                  let owner = (entry[kCGWindowOwnerPID as String] as? Int).map(pid_t.init),
                  let layer = entry[kCGWindowLayer as String] as? Int,
                  let bounds = (entry[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }) else {
                continue
            }
            let alpha = entry[kCGWindowAlpha as String] as? Double ?? 1.0
            rowsByID[id] = (owner, layer, alpha, bounds)
        }
        let boundFrame: CGRect? = rowsByID[bound.id]?.bounds ?? HandsAX.node(bound.window)?.frame
        let app = AXUIElementCreateApplication(bound.pid)
        HandsAX.setTimeout(app)
        let mainWindow = HandsAX.related(app, kAXMainWindowAttribute)
        let boundIsMain = mainWindow.map {
            CFEqual($0, bound.window) || HandsAX.windowID($0) == bound.id
        } ?? false

        var result = [OwnedChild]()
        var seenElements = [AXUIElement]()
        var seenIDs = Set<CGWindowID>([bound.id])
        let me = getpid()

        func appendUnique(_ child: OwnedChild) {
            if let id = child.id {
                if id == bound.id { return }
                if child.pid == me && !HandsGuard.isOwnAllowed(id) { return }
            }
            if let el = child.element, seenElements.contains(where: { CFEqual($0, el) }) { return }
            if child.element == nil, let id = child.id, seenIDs.contains(id) { return }
            if let el = child.element { seenElements.append(el) }
            if let id = child.id { seenIDs.insert(id) }
            result.append(child)
        }

        // 1. Attached sheets (depth 1 & depth 2) & 2. Direct AXPopover children of bound.window.
        // Read kAXChildrenAttribute of bound.window once to avoid redundant AX IPC on WebViews.
        let windowChildren = HandsAX.attribute(bound.window, kAXChildrenAttribute) as? [AXUIElement] ?? []
        var topSheets = HandsAX.attribute(bound.window, "AXSheets") as? [AXUIElement] ?? []
        var directPopovers = [AXUIElement]()
        for child in windowChildren {
            guard let childRole = HandsAX.string(child, kAXRoleAttribute) else { continue }
            if childRole == "AXSheet", !topSheets.contains(where: { CFEqual($0, child) }) {
                topSheets.append(child)
            } else if childRole == "AXPopover", !directPopovers.contains(where: { CFEqual($0, child) }) {
                directPopovers.append(child)
            }
        }
        for sheet in topSheets where HandsAX.pid(sheet) == bound.pid {
            let subrole = HandsAX.string(sheet, kAXSubroleAttribute) ?? ""
            appendUnique(OwnedChild(
                element: sheet,
                id: HandsAX.windowID(sheet),
                pid: bound.pid,
                role: "AXSheet",
                subrole: subrole,
                kind: .attachedSheet
            ))
            for nested in sheetElements(of: sheet) where HandsAX.pid(nested) == bound.pid {
                let nestedSubrole = HandsAX.string(nested, kAXSubroleAttribute) ?? ""
                appendUnique(OwnedChild(
                    element: nested,
                    id: HandsAX.windowID(nested),
                    pid: bound.pid,
                    role: "AXSheet",
                    subrole: nestedSubrole,
                    kind: .nestedSheet
                ))
            }
        }

        if let attrPopovers = HandsAX.attribute(bound.window, "AXPopovers") as? [AXUIElement] {
            for popover in attrPopovers where !directPopovers.contains(where: { CFEqual($0, popover) }) {
                directPopovers.append(popover)
            }
        }
        for popover in directPopovers where HandsAX.pid(popover) == bound.pid {
            let subrole = HandsAX.string(popover, kAXSubroleAttribute) ?? ""
            guard subrole != "AXStandardWindow" else { continue }
            appendUnique(OwnedChild(
                element: popover,
                id: HandsAX.windowID(popover),
                pid: bound.pid,
                role: "AXPopover",
                subrole: subrole,
                kind: .popover
            ))
        }

        // 3. Same-PID non-AXStandardWindow panels/popovers/dialogs from AXWindows + AXFocusedWindow.
        var axCandidates = HandsAX.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        if let focused = HandsAX.focusedWindow(pid: bound.pid),
           !axCandidates.contains(where: { CFEqual($0, focused) }) {
            axCandidates.append(focused)
        }
        for candidate in axCandidates {
            if CFEqual(candidate, bound.window) { continue }
            guard HandsAX.pid(candidate) == bound.pid, !HandsAX.isGone(candidate) else { continue }
            let id = HandsAX.windowID(candidate)
            if let id, id == bound.id { continue }
            if let id, bound.pid == me && !HandsGuard.isOwnAllowed(id) { continue }
            let role = HandsAX.string(candidate, kAXRoleAttribute) ?? ""
            let subrole = HandsAX.string(candidate, kAXSubroleAttribute) ?? ""
            if subrole == "AXStandardWindow" { continue }

            let parentedToBound: Bool = {
                if let p = HandsAX.parent(candidate), CFEqual(p, bound.window) { return true }
                if let w = HandsAX.related(candidate, kAXWindowAttribute), CFEqual(w, bound.window) { return true }
                if let top = HandsAX.related(candidate, "AXTopLevelUIElement"), CFEqual(top, bound.window) { return true }
                return false
            }()
            let isPopoverOfBound = (role == "AXPopover" || subrole == "AXPopover") && (parentedToBound || boundIsMain)
            let row = id.flatMap { rowsByID[$0] }
            let layer = row?.layer ?? 0
            let alpha = row?.alpha ?? 1.0
            let bounds = row?.bounds ?? HandsAX.node(candidate)?.frame
            guard isOwnedChildCandidate(
                windowID: id,
                ownerPID: bound.pid,
                ownerBundle: bound.bundle,
                layer: layer,
                alpha: alpha,
                bounds: bounds,
                role: role,
                subrole: subrole,
                boundID: bound.id,
                boundPID: bound.pid,
                boundFrame: boundFrame,
                boundIsMain: boundIsMain,
                isAttachedSheet: false,
                isPopoverOfBound: isPopoverOfBound
            ) else { continue }

            let kind: OwnedChild.ChildKind = (role == "AXPopover" || subrole == "AXPopover") ? .popover : .floatingPanel
            appendUnique(OwnedChild(
                element: candidate,
                id: id,
                pid: bound.pid,
                role: role,
                subrole: subrole,
                kind: kind
            ))
        }

        // 4. Verified XPC openAndSavePanelService companions overlapping bound.
        if let boundFrame, !boundFrame.isEmpty {
            let serviceContainer = boundFrame.insetBy(dx: -16, dy: -16)
            for entry in onScreenRows {
                guard let id = (entry[kCGWindowNumber as String] as? Int).map(CGWindowID.init),
                      let owner = (entry[kCGWindowOwnerPID as String] as? Int).map(pid_t.init),
                      owner != bound.pid,
                      (entry[kCGWindowAlpha as String] as? Double ?? 1.0) > 0,
                      let bounds = (entry[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                      serviceContainer.intersects(bounds),
                      isPanelService(bundle: bundleID(owner)) else { continue }
                appendUnique(OwnedChild(
                    element: nil,
                    id: id,
                    pid: owner,
                    role: "AXWindow",
                    subrole: "",
                    kind: .panelService
                ))
            }
        }

        return result
    }

    /// Live convenience overload computing owned same-PID companion window IDs for `bound`
    /// (for Wave 2 checks and Wave 3's `HandsAX.swift` occlusion hookup).
    static func ownedCompanions(of bound: HandsMacExecutor.Bound, rows providedRows: [[String: Any]]? = nil) -> Set<CGWindowID> {
        let onScreenRows = providedRows ?? rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        let subs = subroles(bound.pid)
        let sheets = sheetIDs(of: bound.window, pid: bound.pid, rows: onScreenRows, listed: Set(subs.keys))
        let app = AXUIElementCreateApplication(bound.pid)
        HandsAX.setTimeout(app)
        let boundIsMain = HandsAX.related(app, kAXMainWindowAttribute).map {
            CFEqual($0, bound.window) || HandsAX.windowID($0) == bound.id
        } ?? false
        var out = ownedCompanions(
            of: bound.id,
            pid: bound.pid,
            rows: onScreenRows,
            subroles: subs,
            boundIsMain: boundIsMain,
            sheetIDs: sheets,
            allowOwn: HandsGuard.isOwnAllowed
        )
        for child in ownedChildren(of: bound, rows: onScreenRows) where child.pid == bound.pid {
            if let id = child.id, id != bound.id {
                if bound.pid == getpid() && !HandsGuard.isOwnAllowed(id) { continue }
                out.insert(id)
            }
        }
        return out
    }

    /// True when `active` (an app's focused AX window) matches an owned child of `bound`.
    /// When `allowUnobservedSheets` is false (ordinary document focus with no observed sheet/panel),
    /// unexpected attached/nested `AXSheet`s remain excluded so stray keystrokes never enter them.
    static func matchesOwnedWindow(
        _ active: AXUIElement,
        in bound: HandsMacExecutor.Bound,
        allowUnobservedSheets: Bool = false,
        children provided: [OwnedChild]? = nil
    ) -> Bool {
        if CFEqual(active, bound.window) { return true }
        let activeID = HandsAX.windowID(active)
        if let activeID, activeID == bound.id, HandsAX.pid(active) == bound.pid { return true }
        let activeSubrole = HandsAX.string(active, kAXSubroleAttribute) ?? ""
        if activeSubrole == "AXStandardWindow" { return false }
        let family = provided ?? ownedChildren(of: bound)
        for child in family {
            if !allowUnobservedSheets && (child.kind == .attachedSheet || child.kind == .nestedSheet) {
                continue
            }
            if let el = child.element, CFEqual(active, el) { return true }
            if let activeID, let cid = child.id, activeID == cid, HandsAX.pid(active) == child.pid {
                return true
            }
        }
        return false
    }

    /// True when a focused UI element lies inside one of `bound`'s owned child windows/popovers/panels
    /// (for example Numbers' floating formula box or Chart picker popover).
    static func isInsideOwnedChild(
        _ element: AXUIElement,
        of bound: HandsMacExecutor.Bound,
        allowUnobservedSheets: Bool = false,
        alreadyCheckedBound: Bool = false,
        children provided: [OwnedChild]? = nil
    ) -> Bool {
        if !alreadyCheckedBound, HandsAX.belongs(element, to: bound.window) { return false }
        let elPID = HandsAX.pid(element)
        // Fast-path boundary check: reject unrelated processes immediately without enumerating windows.
        if let elPID, elPID != bound.pid, !isPanelService(bundle: bundleID(elPID)) {
            return false
        }
        // Fast-path: if the element's enclosing window/top-level element is already a sibling
        // AXStandardWindow, an AXWebArea, or an unobserved AXSheet, reject immediately without
        // querying CGWindowList / AXWindows / AXPopovers.
        if provided == nil,
           let top = HandsAX.related(element, kAXTopLevelUIElementAttribute) ?? HandsAX.related(element, kAXWindowAttribute) {
            if CFEqual(top, bound.window) { return false }
            let topRole = HandsAX.string(top, kAXRoleAttribute) ?? ""
            let topSubrole = HandsAX.string(top, kAXSubroleAttribute) ?? ""
            if topSubrole == "AXStandardWindow" || topRole == "AXWebArea" { return false }
            if topRole == "AXSheet" && !allowUnobservedSheets { return false }
        }
        let elWindowID = HandsAX.windowID(element)
        let family = provided ?? ownedChildren(of: bound)
        for child in family {
            if !allowUnobservedSheets && (child.kind == .attachedSheet || child.kind == .nestedSheet) {
                continue
            }
            if let el = child.element,
               (CFEqual(element, el) || HandsAX.isInside(element, el) || HandsAX.belongs(element, to: el)) {
                return true
            }
            if let elWindowID, let cid = child.id, elWindowID == cid, elPID == child.pid {
                return true
            }
        }
        return false
    }

    /// True when `element` belongs either to `bound.window` or to a valid owned child in its
    /// `OwnedWindowFamily` (excluding sibling `AXStandardWindow`s and unrelated processes).
    static func ownsFocusElement(
        _ element: AXUIElement,
        in bound: HandsMacExecutor.Bound,
        allowUnobservedSheets: Bool = false,
        alreadyCheckedBound: Bool = false,
        children provided: [OwnedChild]? = nil
    ) -> Bool {
        if !alreadyCheckedBound, HandsAX.belongs(element, to: bound.window) { return true }
        return isInsideOwnedChild(
            element, of: bound, allowUnobservedSheets: allowUnobservedSheets,
            alreadyCheckedBound: true, children: provided
        )
    }
}
