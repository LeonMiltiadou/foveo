import AppKit
import ApplicationServices

extension HandsMacExecutor {
    // MARK: Actions

    func actions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return names as? [String] ?? []
    }

    func settable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var result = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, attribute as CFString, &result) == .success && result.boolValue
    }

    func axDone(_ error: AXError) -> Bool { error == .success || error == .cannotComplete }

    /// Candidate metadata used by `selectPostScrollWebCandidate` for bounded, fail-closed
    /// post-scroll web element re-resolution inside the same `AXWebArea`.
    struct WebNodeMatchCandidate: Equatable {
        let id: Int
        let role: String
        let name: String
        let fingerprint: String
        let matchesParent: Bool
        let occurrenceInParent: Int?
        let secure: Bool
        let refuses: Bool
    }

    /// Pure fail-closed selector for post-scroll web element re-resolution:
    /// - Requires exact `role`, normalized `name`, and `fingerprint` on a non-secure, non-refusing node.
    /// - Resolves when there is a unique match (`count == 1`).
    /// - When multiple identical nodes exist, resolves ONLY if there is a unique match inside the
    ///   exact recorded parent container at the exact recorded sibling occurrence index.
    /// - Otherwise returns `nil` (never guesses among ambiguous links).
    static func selectPostScrollWebCandidate(
        targetRole: String,
        targetName: String,
        targetFingerprint: String,
        targetOccurrenceInParent: Int?,
        candidates: [WebNodeMatchCandidate],
        partialWalk: Bool = false
    ) -> Int? {
        guard !partialWalk, HandsRefs.identifiable(targetFingerprint) else { return nil }
        let wantName = HandsText.normalize(targetName)
        let matches = candidates.filter { candidate in
            !candidate.secure && !candidate.refuses
                && candidate.role == targetRole
                && HandsText.normalize(candidate.name) == wantName
                && candidate.fingerprint == targetFingerprint
        }
        if matches.count == 1 { return matches[0].id }
        guard matches.count > 1, let wantOccurrence = targetOccurrenceInParent else { return nil }
        let parentMatches = matches.filter { $0.matchesParent && $0.occurrenceInParent == wantOccurrence }
        return parentMatches.count == 1 ? parentMatches[0].id : nil
    }

    /// Records the sibling occurrence index of `element` among children of `parent` sharing the same
    /// `(role, normalizedName, fingerprint)` so post-scroll re-resolution can disambiguate repeat links
    /// inside the same parent without ever guessing across unrelated containers.
    private static func siblingOccurrenceIndex(
        of element: AXUIElement,
        in parent: AXUIElement?,
        role: String,
        normalizedName: String,
        fingerprint: String
    ) -> Int? {
        guard let parent, let children = HandsAX.attribute(parent, kAXChildrenAttribute) as? [AXUIElement] else {
            return nil
        }
        var occurrence = 0
        for child in children.prefix(400) {
            if CFEqual(child, element) { return occurrence }
            if let childNode = HandsAX.node(child),
               childNode.role == role,
               HandsText.normalize(childNode.name) == normalizedName,
               childNode.fingerprint == fingerprint {
                occurrence += 1
            }
        }
        return nil
    }

    /// Bounded, single-pass narrow re-resolution inside the same `AXWebArea` after `revealForAction`
    /// actually scrolled a web page and Chromium recycled or drifted the AX handle.
    private func reResolveScrolledWebNode(
        original: HandsNode,
        webArea: AXUIElement?,
        parentBefore: AXUIElement?,
        occurrenceInParent: Int?,
        in bound: Bound
    ) -> HandsNode? {
        guard HandsRefs.identifiable(original.fingerprint),
              let page = webArea.flatMap({ !HandsAX.isGone($0) && owns($0, in: bound) ? $0 : nil })
                ?? Self.webArea(bound.window),
              owns(page, in: bound) else {
            return nil
        }
        let targetNormName = HandsText.normalize(original.name)
        var nodesByIndex = [HandsNode]()
        var candidates = [WebNodeMatchCandidate]()
        var parentOccurrenceCounters = [HandsRefs.AXElementKey: Int]()
        let partial = HandsAX.walk(page, budget: 0.25, maxNodes: 2500, strict: true, includeOffscreen: true) { item, _, parents in
            guard item.role == original.role,
                  HandsText.normalize(item.name) == targetNormName,
                  item.fingerprint == original.fingerprint else {
                return true
            }
            let directParent = parents.last?.element
            let matchesParent = parentBefore.flatMap { want in
                directParent.map { CFEqual($0, want) }
            } ?? false
            let occIndex: Int?
            if let directParent {
                let key = HandsRefs.AXElementKey(element: directParent)
                let currentCount = parentOccurrenceCounters[key, default: 0]
                parentOccurrenceCounters[key] = currentCount + 1
                occIndex = currentCount
            } else {
                occIndex = nil
            }
            let idx = nodesByIndex.count
            nodesByIndex.append(item)
            candidates.append(WebNodeMatchCandidate(
                id: idx,
                role: item.role,
                name: item.name,
                fingerprint: item.fingerprint,
                matchesParent: matchesParent,
                occurrenceInParent: occIndex,
                secure: item.secure,
                refuses: item.refuses
            ))
            return true
        }
        guard let selected = Self.selectPostScrollWebCandidate(
            targetRole: original.role,
            targetName: original.name,
            targetFingerprint: original.fingerprint,
            targetOccurrenceInParent: occurrenceInParent,
            candidates: candidates,
            partialWalk: partial
        ) else {
            return nil
        }
        let found = nodesByIndex[selected]
        guard owns(found.element, in: bound), !found.secure, !found.refuses else { return nil }
        return found
    }

    func perform(_ step: JSONObject, node: HandsNode?, destination: KeyboardDestination?, bound: Bound,
                         settle: HandsSettle, checkApproval: () -> Outcome?, approvedButton: ApprovedButton? = nil) -> Outcome {
        let settleTime = Self.settleQuiet
        let verb = step.string("do")
        var bound = bound
        // A disabled control refuses; a gallery tile SwiftUI reports as disabled still selects and opens.
        if let node, node.refuses, ["press", "fill", "type", "select", "toggle", "key"].contains(verb) {
            return Outcome(status: "failed", stop: "disabled")
        }
        // An open menu can consume text as commands even when the page still
        // reports the previous editor as focused. Keep Escape available.
        if ["fill", "type", "key", "select_text", "menu"].contains(verb), step.string("key") != "Escape",
           let menu = keyboardMenu(bound) {
            if let surface = menu.updatingAddress {
                let end = ProcessInfo.processInfo.systemUptime + 0.25
                let stamp = gate.inputStamp
                let pauses = gate.observe().pauses
                var blocked = false
                while gate.isRunning, !gate.recentInput, gate.inputStamp == stamp,
                      gate.observe().pauses == pauses, !HandsGuard.secureInputOn,
                      ProcessInfo.processInfo.systemUptime < end {
                    Thread.sleep(forTimeInterval: 0.025)
                    if HandsAX.isGone(surface) { break }
                    let state = menuWatch.addressSuggestions(surface, pid: bound.pid)
                    if state == .blocking { blocked = true; break }
                    if state == .passive { break }
                }
                if blocked { return menu }
                if let remaining = keyboardMenu(bound) { return remaining }
            } else {
                return menu
            }
        }
        if let rawPanel = bound.panel, verb != "wait", verb != "assert" {
            let requireFieldFocus = verb != "press"
            // Mid-plan Go-to-Folder dismissal unwind: for targeted parent Save-sheet presses
            // (e.g. `press "Save"` right after `Enter` dismissed Go to Folder in the same plan),
            // unwind `location` cleanly once dismissed while keeping stale untargeted keys rejected.
            let panel = requireFieldFocus ? rawPanel : rawPanel.unwound(in: bound)
            bound.panel = panel
            var focusedOK = keyboardWindow(bound, requirePanelFieldFocus: requireFieldFocus)
            if !focusedOK, gate.isRunning, !gate.recentInput {
                let deadline = ProcessInfo.processInfo.systemUptime + 0.25
                while !focusedOK, gate.isRunning, !gate.recentInput, ProcessInfo.processInfo.systemUptime < deadline {
                    settle.wait(quiet: 0.02, cap: 0.04)
                    if !requireFieldFocus {
                        bound.panel = rawPanel.unwound(in: bound)
                    }
                    focusedOK = keyboardWindow(bound, requirePanelFieldFocus: requireFieldFocus)
                }
            }
            guard focusedOK, !gate.recentInput, gate.isRunning else { return focusFailure(bound) }
            let livePanel = bound.panel ?? panel
            if verb == "press" {
                guard livePanel.location == nil, let node, HandsAX.isInside(node.element, livePanel.sheet) else { return Outcome(status: "failed", stop: "dialog") }
            } else if verb == "key", !livePanel.allowsKey(step.string("key")) {
                return Outcome(status: "failed", stop: "dialog")
            }
        }
        if let rawAttached = bound.attachedSheet, verb != "wait", verb != "assert" {
            if verb == "press", rawAttached.dismissed(bound) {
                bound.attachedSheet = rawAttached.unwound(in: bound)
            }
            if let attached = bound.attachedSheet {
                var focusedOK = keyboardWindow(bound)
                if !focusedOK, gate.isRunning, !gate.recentInput {
                    let deadline = ProcessInfo.processInfo.systemUptime + 0.25
                    while !focusedOK, gate.isRunning, !gate.recentInput, ProcessInfo.processInfo.systemUptime < deadline {
                        settle.wait(quiet: 0.02, cap: 0.04)
                        focusedOK = keyboardWindow(bound)
                    }
                }
                guard focusedOK, !gate.recentInput, gate.isRunning else { return focusFailure(bound) }
                if let node, !attached.owns(node.element, in: bound) {
                    return Outcome(status: "failed", stop: "dialog")
                }
            }
        }
        if let node, ["fill", "focus", "select_text"].contains(verb) {
            guard owns(node.element, in: bound) else { return focusFailure(bound) }
            if bound.panel == nil, bound.attachedSheet == nil, !HandsWindows.sheetElements(of: bound.window).isEmpty { return Outcome(status: "failed", stop: "dialog") }
        }
        func revealForAction(_ node: HandsNode, scrolled: inout Bool) -> Outcome? {
            let shown = reveal(node, in: bound, settle: settle, quiet: settleTime, scrolled: &scrolled)
            // Scrolling can change the approved form or remove the control.
            // Report that before suggesting another scroll. Preserve takeover
            // and interruption results, and never retry the action.
            if shown.stop == "not_visible", let failure = checkApproval() { return failure }
            return shown.status == "ok" ? nil : shown
        }
        var node = node
        if let webNode = node, ["fill", "select_text", "focus", "type"].contains(verb),
           let webAreaBefore = Self.webArea(of: webNode.element) {
            var didScroll = false
            let revealFailure = revealForAction(webNode, scrolled: &didScroll)
            if let revealFailure {
                if didScroll, revealFailure.stop == "not_visible", approvedButton == nil, gate.isRunning,
                   let rebuilt = reResolveScrolledWebNode(
                       original: webNode, webArea: webAreaBefore, parentBefore: nil,
                       occurrenceInParent: nil, in: bound
                   ) {
                    node = rebuilt
                } else {
                    return revealFailure
                }
            } else if gate.isRunning, let fresh = HandsAX.node(webNode.element),
                      fresh.fingerprint == webNode.fingerprint, !fresh.secure, !fresh.refuses {
                node = fresh
            } else if didScroll, approvedButton == nil, gate.isRunning,
                      let rebuilt = reResolveScrolledWebNode(
                          original: webNode, webArea: webAreaBefore, parentBefore: nil,
                          occurrenceInParent: nil, in: bound
                      ) {
                node = rebuilt
            } else {
                return Outcome(status: "failed", stop: "target_changed")
            }
        }
        switch verb {
        case "menu":
            guard let destination, case .success(let current) = HandsApplicationMenu.item(pid: bound.pid, step: step),
                  CFEqual(destination.target, current.element), actions(current.element).contains(kAXPressAction as String) else {
                return Outcome(status: "failed", stop: "target_changed")
            }
            guard HandsAX.string(current.element, kAXTitleAttribute) == current.name,
                  HandsAX.attribute(current.element, kAXEnabledAttribute) as? Bool == true,
                  gate.isRunning else { return Outcome(status: "failed", stop: "target_changed") }
            guard Self.selectedRange(destination.focused) == destination.range else { return focusFailure(bound) }
            if let failure = inputBlocker(destination.focused, bound) ?? checkApproval() { return failure }
            let leaf = (step["path"] as? [String])?.last?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let isCopyMenu = leaf == "copy" || leaf == "cut"
            let isSaveMenu = leaf == "save"
            let saveBeforeMenu = isSaveMenu ? HandsObserved.DocumentSaveState.read(window: bound.window) : nil
            let isFinderRenameMenu = bound.bundle == "com.apple.finder" && leaf == "rename"
            let renameItem = isFinderRenameMenu
                ? Self.finderSelectedItem(from: destination.focused, in: bound).flatMap { FinderItem.read($0.item, in: bound) }
                : nil
            // Read-only counter check (never reads or writes pasteboard contents).
            let pasteboardBefore = isCopyMenu ? NSPasteboard.general.changeCount : nil
            let menuBefore = HandsObserved.read(pid: bound.pid, window: bound.window)
            let controlsBefore = HandsObserved.WindowControls.read(window: bound.window)
            let sheetsBeforeMenu = HandsWindows.sheetElements(of: bound.window)
            let modalsBeforeMenu = modalCount(bound)
            let focusedWindowBeforeMenu = HandsAX.focusedWindow(pid: bound.pid).flatMap(HandsAX.windowID)
            let alertIDsBeforeMenu = HandsWindows.alertWindowIDs(
                pid: bound.pid,
                rows: HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
            )
            let markBeforeRead = HandsAX.readString(current.element, "AXMenuItemMarkChar")
            let markBefore: String? = markBeforeRead.ok ? (markBeforeRead.value ?? "") : nil
            func menuSheetOpened() -> String? {
                let sheetsNow = HandsWindows.sheetElements(of: bound.window)
                let hasNewSheet = sheetsNow.contains { candidate in !sheetsBeforeMenu.contains { CFEqual(candidate, $0) } }
                let modalsNow = modalCount(bound)
                let focusedChangedToModal: Bool = {
                    guard let active = HandsAX.focusedWindow(pid: bound.pid),
                          let activeID = HandsAX.windowID(active),
                          activeID != bound.id, activeID != focusedWindowBeforeMenu else { return false }
                    let role = HandsAX.string(active, kAXRoleAttribute) ?? ""
                    let subrole = HandsAX.string(active, kAXSubroleAttribute) ?? ""
                    let modal = HandsAX.attribute(active, kAXModalAttribute) as? Bool == true
                    return role == "AXSheet" || modal || ["AXDialog", "AXSystemDialog"].contains(subrole)
                }()
                let rowsNow = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
                let newAlert = HandsWindows.newAlertWindow(
                    pid: bound.pid, boundID: bound.id,
                    beforeAppIDs: alertIDsBeforeMenu.app, beforePanelServiceIDs: alertIDsBeforeMenu.panelService,
                    rows: rowsNow, panelFrame: windowFrame(bound)
                ) != nil
                return HandsObserved.menuSheetEvidence(
                    sheetCountBefore: sheetsBeforeMenu.count,
                    sheetCountAfter: sheetsNow.count,
                    hasNewSheetElement: hasNewSheet,
                    modalCountBefore: modalsBeforeMenu,
                    modalCountAfter: modalsNow,
                    focusedChangedToDialogOrSheet: focusedChangedToModal,
                    newAlertWindowDetected: newAlert
                )
            }
            let menuAction = HandsAX.performActionResult(
                current.element,
                kAXPressAction as CFString,
                timeout: 1.5,
                abort: { [gate] in gate.isStopped }
            )
            if menuAction.aborted {
                return Outcome(status: "unknown", interrupted: true)
            }
            settle.wait(quiet: settleTime)
            if menuAction.error != .success {
                if menuAction.timedOut || menuAction.error == .cannotComplete,
                   let evidence = menuSheetOpened() {
                    return Outcome(effect: "confirmed", evidence: evidence)
                }
                return Outcome(status: "failed",
                               stop: (menuAction.timedOut || menuAction.error == .cannotComplete) ? "app_not_responding" : "target_changed",
                               detail: "Check the command's effect before trying it again.")
            }
            if let renameItem {
                return beginRename(renameItem, in: bound)
            }
            if HandsRules.layoutMenu(step, in: bound.bundle),
               let app = NSRunningApplication(processIdentifier: bound.pid),
               app.bundleIdentifier == bound.bundle, app.bundleURL?.path == "/System/Applications/TextEdit.app" {
                return layoutResult(step, in: bound)
            }
            if let pasteboardBefore, NSPasteboard.general.changeCount != pasteboardBefore {
                return Outcome(effect: "confirmed", evidence: "clipboard_changed")
            }
            if let evidence = menuSheetOpened() {
                return Outcome(effect: "confirmed", evidence: evidence)
            }
            if let saveBeforeMenu,
               let evidence = HandsObserved.DocumentSaveState.confirmedSave(
                   before: saveBeforeMenu,
                   after: HandsObserved.DocumentSaveState.read(window: bound.window)
               ) {
                desktop.clearDirtyByAgent(bound.id)
                return Outcome(effect: "confirmed", evidence: evidence)
            }
            let menuAfter = HandsObserved.read(pid: bound.pid, window: bound.window)
            if let evidence = HandsObserved.menuEvidence(before: menuBefore, after: menuAfter) {
                return Outcome(effect: "confirmed", evidence: evidence)
            }
            if let evidence = HandsObserved.WindowControls.confirmedAppearance(
                before: controlsBefore,
                after: HandsObserved.WindowControls.read(window: bound.window)
            ) {
                return Outcome(effect: "confirmed", evidence: evidence)
            }
            let parentPath: [String]? = (step["path"] as? [String]).flatMap { $0.count >= 2 ? Array($0.dropLast()) : nil }
            let deadline = ProcessInfo.processInfo.systemUptime + 0.75
            while gate.isRunning && !gate.recentInput && frontmostMatches(bound) {
                if let evidence = menuSheetOpened() {
                    return Outcome(effect: "confirmed", evidence: evidence)
                }
                if let saveBeforeMenu,
                   let evidence = HandsObserved.DocumentSaveState.confirmedSave(
                       before: saveBeforeMenu,
                       after: HandsObserved.DocumentSaveState.read(window: bound.window)
                   ) {
                    desktop.clearDirtyByAgent(bound.id)
                    return Outcome(effect: "confirmed", evidence: evidence)
                }
                if let evidence = HandsObserved.menuEvidence(before: menuBefore, after: HandsObserved.read(pid: bound.pid, window: bound.window)) {
                    return Outcome(effect: "confirmed", evidence: evidence)
                }
                if keyboardWindow(bound) {
                    if let evidence = HandsObserved.WindowControls.confirmedAppearance(
                        before: controlsBefore,
                        after: HandsObserved.WindowControls.read(window: bound.window)
                    ) {
                        return Outcome(effect: "confirmed", evidence: evidence)
                    }
                    if let parentPath, case .success = HandsApplicationMenu.choices(pid: bound.pid, path: parentPath) {
                        let status: String
                        let markAfter: String?
                        switch HandsApplicationMenu.item(pid: bound.pid, step: step) {
                        case .success(let item):
                            status = "ok"
                            let read = HandsAX.readString(item.element, "AXMenuItemMarkChar")
                            markAfter = read.ok ? (read.value ?? "") : nil
                        case .failure(let failure):
                            status = failure.code
                            markAfter = nil
                        }
                        if let evidence = HandsObserved.menuItemEvidence(markBefore: markBefore, markAfter: markAfter, itemStatus: status, parentValid: true) {
                            return Outcome(effect: "confirmed", evidence: evidence)
                        }
                    }
                }
                guard ProcessInfo.processInfo.systemUptime < deadline else { break }
                settle.wait(quiet: 0.03, cap: 0.05)
            }
            return Outcome(effect: "sent")
        case "press":
            guard var node else { return Outcome(status: "failed", stop: "not_found") }
            if node.role == "radio" {
                // A direct press is explicit even when the browser omits AXValue.
                // Never infer that the selection changed from dispatch alone.
                if node.checked == nil {
                    guard let current = currentChoice(node, in: bound), current.role == "radio",
                          gate.isRunning, !gate.recentInput else { return Outcome(status: "failed", stop: "target_changed") }
                    if Self.inWebArea(current.element) {
                        // Stock Chromium sometimes acknowledges AXPress without
                        // selecting the radio. Choose one native action up front.
                        guard canPost, keyboardWindow(bound), !HandsGuard.secureInputOn,
                              let (code, flags) = HandsSynthetic.parse("Space"),
                              let down = synthetic.key(code, down: true, flags: flags),
                              let up = synthetic.key(code, down: false, flags: flags) else { return focusFailure(bound) }
                        let pauses = gate.observe().pauses
                        _ = AXUIElementSetAttributeValue(current.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                        settle.wait(quiet: settleTime)
                        guard let focused = awaitFocus(current.element, bound: bound, settle: settle),
                              CFEqual(focused, current.element), currentChoice(node, in: bound)?.role == "radio",
                              !gate.recentInput, gate.observe().pauses == pauses else { return focusFailure(bound) }
                        if let failure = keyboardMenu(bound) ?? inputBlocker(focused, bound) ?? checkApproval() { return failure }
                        post(down, pid: bound.pid)
                        post(up, pid: bound.pid)
                    } else {
                        let radioAction = HandsAX.performActionResult(
                            current.element,
                            kAXPressAction as CFString,
                            timeout: 1.5,
                            abort: { [gate] in gate.isStopped }
                        )
                        if radioAction.aborted { return Outcome(status: "unknown", interrupted: true) }
                        if !radioAction.mayHaveActed { return Outcome(status: "failed", stop: "step_failed") }
                    }
                    settle.wait(quiet: settleTime)
                    return currentChoice(node, in: bound)?.checked == true
                        ? Outcome(effect: "confirmed", evidence: "checked_changed") : Outcome(effect: "sent")
                }
                return perform(["do": "toggle", "on": true], node: node, destination: nil, bound: bound, settle: settle, checkApproval: checkApproval)
            }
            if let item = FinderItem.read(node.element, in: bound) {
                guard keyboardWindow(bound), gate.isRunning, !gate.recentInput,
                      !HandsGuard.secureInputOn, HandsAX.node(node.element)?.fingerprint == node.fingerprint else {
                    return focusFailure(bound)
                }
                if !item.selected(in: bound) {
                    // One selection operation only. Never fall through to a second click.
                    if settable(item.list, kAXSelectedRowsAttribute) {
                        AXUIElementSetAttributeValue(item.list, kAXSelectedRowsAttribute as CFString, [item.row] as CFArray)
                    } else if settable(item.list, kAXSelectedChildrenAttribute) {
                        AXUIElementSetAttributeValue(item.list, kAXSelectedChildrenAttribute as CFString, [item.row] as CFArray)
                    } else if settable(item.row, kAXSelectedAttribute) {
                        AXUIElementSetAttributeValue(item.row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                    } else {
                        let attempt = click(node, bound: bound, settle: settle, quiet: settleTime, webPauses: nil)
                        guard attempt.status == "ok" else { return attempt }
                    }
                    settle.wait(quiet: settleTime)
                }
                // Keep keyboard focus on the selected Finder view container so subsequent Enter / Rename
                // shortcuts act on the chosen icon/row rather than staying stranded on a sidebar or toolbar.
                // Recheck the input gate and window ownership before performing this second AX write.
                if gate.isRunning, !gate.recentInput, keyboardWindow(bound), !HandsGuard.secureInputOn {
                    let focusedNow = HandsAX.focusedElement(pid: bound.pid)
                    let focusOnItemView = focusedNow.map {
                        CFEqual($0, item.list) || HandsAX.isInside($0, item.list) || Self.finderSameItem($0, item.row)
                    } == true
                    if !focusOnItemView {
                        if settable(item.list, kAXFocusedAttribute) {
                            AXUIElementSetAttributeValue(item.list, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                            settle.wait(quiet: settleTime)
                        } else if settable(item.row, kAXFocusedAttribute) {
                            AXUIElementSetAttributeValue(item.row, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                            settle.wait(quiet: settleTime)
                        } else if let scrollParent = HandsAX.parent(item.list),
                                  HandsAX.string(scrollParent, kAXRoleAttribute) == "AXScrollArea",
                                  settable(scrollParent, kAXFocusedAttribute) {
                            AXUIElementSetAttributeValue(scrollParent, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                            settle.wait(quiet: settleTime)
                        }
                    }
                }
                let confirmedSelection = settle.reconcile {
                    guard gate.isRunning, keyboardWindow(bound) else { return nil }
                    return item.selected(in: bound) ? "selection_changed" : nil
                }
                guard confirmedSelection != nil, keyboardWindow(bound) else {
                    return Outcome(status: "failed", effect: "unverified", stop: "target_changed",
                                   detail: "Finder did not confirm the requested selection. No shortcut followed.")
                }
                return Outcome(effect: "confirmed", evidence: "selection_changed")
            }
            if let approvedButton {
                if let failure = checkApproval() { return failure }
                node = approvedButton.current
            }
            let webAreaBefore = Self.webArea(of: node.element)
            let web = approvedButton != nil || webAreaBefore != nil
            let pauses = gate.observe().pauses
            if web {
                let likelyNeedsScroll: Bool = {
                    guard approvedButton == nil else { return false }
                    guard let rect = node.frame, !rect.isEmpty, let win = windowFrame(bound) else { return true }
                    return !win.insetBy(dx: 2, dy: 2).contains(rect)
                }()
                let parentBefore = likelyNeedsScroll ? HandsAX.parent(node.element) : nil
                let occurrenceBefore = likelyNeedsScroll ? Self.siblingOccurrenceIndex(
                    of: node.element, in: parentBefore, role: node.role,
                    normalizedName: HandsText.normalize(node.name), fingerprint: node.fingerprint
                ) : nil
                var didScroll = false
                if let failure = revealForAction(node, scrolled: &didScroll) {
                    if didScroll, failure.stop == "not_visible", approvedButton == nil, gate.isRunning,
                       gate.observe().pauses == pauses,
                       let rebuilt = reResolveScrolledWebNode(
                           original: node, webArea: webAreaBefore, parentBefore: parentBefore,
                           occurrenceInParent: occurrenceBefore, in: bound
                       ) {
                        node = rebuilt
                    } else {
                        return failure
                    }
                }
                if let approvedButton, HandsAX.isDetachedOrGone(node.element) {
                    if let failure = checkApproval() { return failure }
                    node = approvedButton.current
                }
                if let fresh = HandsAX.node(node.element), fresh.fingerprint == node.fingerprint,
                   !fresh.secure, !fresh.refuses, gate.observe().pauses == pauses {
                    node = fresh
                } else if didScroll, approvedButton == nil, gate.isRunning, gate.observe().pauses == pauses,
                          let rebuilt = reResolveScrolledWebNode(
                              original: node, webArea: webAreaBefore, parentBefore: parentBefore,
                              occurrenceInParent: occurrenceBefore, in: bound
                          ) {
                    node = rebuilt
                } else {
                    return Outcome(status: "failed", stop: "target_changed")
                }
            }
            if actions(node.element).contains(kAXPressAction as String) {
                let menuItem = node.role == "menuitem" && !web
                let before = menuItem ? HandsObserved.read(pid: bound.pid, window: bound.window) : nil
                let control = menuItem ? nil : HandsObserved.ControlState.read(node.element)
                func linkedStatus() -> AXUIElement? {
                    guard !web, let links = HandsAX.attribute(node.element, "AXLinkedUIElements") as? [AXUIElement],
                          links.count == 1, let candidate = links.first, owns(candidate, in: bound),
                          let item = HandsAX.node(candidate), !item.secure else { return nil }
                    if item.axRole == "AXStaticText" { return candidate }
                    if item.children.count == 1, let child = item.children.first, owns(child, in: bound),
                       let inner = HandsAX.node(child), !inner.secure, inner.axRole == "AXStaticText" {
                        return child
                    }
                    return nil
                }
                let status = linkedStatus()
                let prior = status.flatMap { HandsAX.node($0)?.valueText }
                let calcDisplayBefore = !web && bound.bundle == "com.apple.calculator" ? HandsCalculator.displaySnapshot(in: bound.window) : nil
                let notesBefore = !web && !menuItem && bound.bundle == "com.apple.Notes"
                    ? HandsObserved.NotesState.read(pid: bound.pid, window: bound.window) : nil
                let titleBeforePress = HandsAX.string(bound.window, kAXTitleAttribute)
                let addressBeforeRaw = Self.documentAddress(of: bound)
                let addressBeforePress: String? = addressBeforeRaw.isEmpty ? nil : addressBeforeRaw
                let webURLBeforePress = web ? webAreaBefore.flatMap { HandsAX.string($0, "AXURL") } : nil
                let webTitleBeforePress = web ? webAreaBefore.flatMap { HandsAX.string($0, kAXTitleAttribute) } : nil
                let saveStateBeforePress: HandsObserved.DocumentSaveState? = (bound.panel != nil || bound.attachedSheet != nil)
                    ? HandsObserved.DocumentSaveState.read(window: bound.window) : nil
                let docPathBeforePress = (bound.panel != nil || bound.attachedSheet != nil)
                    ? (HandsAX.string(bound.window, "AXDocument") ?? "") : ""
                let sheets = HandsWindows.sheetElements(of: bound.window)
                let nestedSheetsBefore: [AXUIElement] = {
                    var list = [AXUIElement]()
                    for sheet in sheets { list.append(contentsOf: HandsWindows.sheetElements(of: sheet)) }
                    if let panelSheet = bound.panel?.sheet {
                        for child in HandsWindows.sheetElements(of: panelSheet) where !list.contains(where: { CFEqual($0, child) }) {
                            list.append(child)
                        }
                    }
                    if let attached = bound.attachedSheet?.sheet {
                        for child in HandsWindows.sheetElements(of: attached) where !list.contains(where: { CFEqual($0, child) }) {
                            list.append(child)
                        }
                    }
                    return list
                }()
                let modalsBeforePress = modalCount(bound)
                let focusedWindowBeforePress = HandsAX.focusedWindow(pid: bound.pid).flatMap(HandsAX.windowID)
                let panelSheetID = bound.panel.flatMap { HandsAX.windowID($0.sheet) }
                let alertIDsBefore = HandsWindows.alertWindowIDs(
                    pid: bound.pid,
                    rows: HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
                )
                let hit: Bool
                if !web {
                    hit = true
                } else if let settled = settlePageHit(
                    node, bound: bound, settle: settle, pauses: pauses,
                    timeout: 0.30, allowStickyNudge: approvedButton == nil
                ) {
                    node = settled
                    hit = true
                } else {
                    hit = false
                }
                let input = gate.inputStamp
                if let failure = checkApproval() { return failure }
                if let fresh = approvedButton?.current, !CFEqual(node.element, fresh.element) {
                    // A hit on the old button cannot authorize its replacement.
                    guard let settledFresh = settlePageHit(
                        fresh, bound: bound, settle: settle, pauses: pauses,
                        timeout: 0.30, allowStickyNudge: false
                    ) else { return Outcome(status: "failed", stop: "target_changed") }
                    guard gate.inputStamp == input else { return Outcome(status: "failed", stop: "input_during_approval") }
                    node = settledFresh
                } else if !hit {
                    return Outcome(status: "failed", stop: "target_changed",
                                   detail: "The page no longer reports the same control at the press point. Nothing was pressed.")
                }
                guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
                if gate.observe().pauses != pauses { return Outcome(status: "failed", stop: "target_changed") }
                if ["checkbox", "switch"].contains(node.role), web || node.checked != nil {
                    return changeChoice(node, to: node.checked.map { !$0 }, in: bound, settle: settle, quiet: settleTime, checkApproval: checkApproval)
                }
                // Read the same object once more after approval and subscription.
                guard let current = HandsAX.node(node.element), current.fingerprint == node.fingerprint,
                      !current.secure, !current.refuses, gate.isRunning, gate.observe().pauses == pauses else {
                    return Outcome(status: "failed", stop: "target_changed")
                }
                let pressAction = HandsAX.performActionResult(
                    node.element,
                    kAXPressAction as CFString,
                    timeout: 1.5,
                    abort: { [gate] in gate.isStopped }
                )
                if pressAction.aborted {
                    return Outcome(status: "unknown", interrupted: true)
                }
                let pressed = pressAction.mayHaveActed
                settle.wait(quiet: settleTime)
                // A button that takes itself away (New Board, a sheet's Done) can report the press as failed
                // because it was gone before the answer came: the view moving on is the proof it worked.
                // Anything else counts only when it was read both times: a failed read is not a change, and an
                // Accessibility notification alone is not proof.
                // A web view replacing its button on a timer proves nothing
                // about the press. Look for an independently observable change.
                if let before {
                    guard pressed || HandsAX.isGone(node.element) || settle.changed else {
                        return Outcome(status: "failed", stop: "step_failed")
                    }
                    let after = HandsObserved.read(pid: bound.pid, window: bound.window)
                    return Outcome.read(HandsObserved.menuEvidence(before: before, after: after), otherwise: "unverified")
                }
                let busyPattern = #"(…|\.\.\.|\b(saving|loading|pending)\b)"#
                let errorPattern = #"\b(error|failed|failure)\b"#
                var sawBusy = false
                let isStandaloneSheetOrPanel = bound.panel == nil && bound.attachedSheet == nil
                    && (HandsAX.string(bound.window, kAXRoleAttribute) == "AXSheet" || isStandaloneFilePanel(bound))
                let allowStandaloneDismissal = isStandaloneSheetOrPanel && step["expect"] == nil
                func readReceiver() -> String? {
                    if let attached = bound.attachedSheet, attached.dismissed(bound) { return "window_closed" }
                    if allowStandaloneDismissal, isStandaloneWindowDismissed(bound) { return "window_closed" }
                    if HandsAX.isGone(bound.window) || (!web && HandsAX.isGone(node.element)) { return "element_gone" }
                    if let direct = control?.change(on: node.element) { return direct }
                    if let calcDisplayBefore, let calcDisplayAfter = HandsCalculator.displaySnapshot(in: bound.window),
                       calcDisplayAfter != calcDisplayBefore {
                        return "display_changed"
                    }
                    if let notesBefore,
                       let notesChange = HandsObserved.NotesState.confirmedChange(
                           before: notesBefore,
                           after: HandsObserved.NotesState.read(pid: bound.pid, window: bound.window)
                       ) {
                        return notesChange
                    }
                    if let status, let prior, let current = linkedStatus(), CFEqual(status, current),
                       let next = HandsAX.node(current)?.valueText, !next.isEmpty {
                        let busy = next.range(of: busyPattern, options: [.regularExpression, .caseInsensitive]) != nil
                        if busy, next != prior { sawBusy = true }
                        if (next != prior || sawBusy), !busy,
                           next.range(of: errorPattern, options: [.regularExpression, .caseInsensitive]) == nil {
                            return "display_changed"
                        }
                    }
                    let currentSheets = HandsWindows.sheetElements(of: bound.window)
                    if currentSheets.contains(where: { candidate in !sheets.contains { CFEqual(candidate, $0) } }) {
                        return "sheet_opened"
                    }
                    // Detect nested child alerts (e.g. Save/Export "already exists. Do you want to replace it?")
                    // attached to a Save sheet, or separate modal/XPC alert windows spawned by Save.
                    var activeParentSheets = currentSheets
                    if let panelSheet = bound.panel?.sheet, !activeParentSheets.contains(where: { CFEqual($0, panelSheet) }) {
                        activeParentSheets.append(panelSheet)
                    }
                    if let attached = bound.attachedSheet?.sheet, !activeParentSheets.contains(where: { CFEqual($0, attached) }) {
                        activeParentSheets.append(attached)
                    }
                    for parentSheet in activeParentSheets {
                        if HandsWindows.sheetElements(of: parentSheet).contains(where: { candidate in
                            !nestedSheetsBefore.contains { CFEqual(candidate, $0) }
                        }) {
                            return "sheet_opened"
                        }
                    }
                    if modalCount(bound) > modalsBeforePress {
                        return "sheet_opened"
                    }
                    if let active = HandsAX.focusedWindow(pid: bound.pid),
                       let activeID = HandsAX.windowID(active),
                       activeID != bound.id, activeID != focusedWindowBeforePress, activeID != panelSheetID {
                        let role = HandsAX.string(active, kAXRoleAttribute) ?? ""
                        let subrole = HandsAX.string(active, kAXSubroleAttribute) ?? ""
                        let modal = HandsAX.attribute(active, kAXModalAttribute) as? Bool == true
                        if role == "AXSheet" || modal || ["AXDialog", "AXSystemDialog"].contains(subrole) {
                            return "sheet_opened"
                        }
                    }
                    let rowsNow = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
                    let alertHostFrame: CGRect? = {
                        if let panel = bound.panel { return HandsAX.node(panel.sheet)?.frame ?? windowFrame(bound) }
                        if let attached = bound.attachedSheet { return HandsAX.node(attached.sheet)?.frame ?? windowFrame(bound) }
                        if hasPanelServiceCompanion(bound) || isStandaloneFilePanel(bound) { return windowFrame(bound) }
                        return nil
                    }()
                    if HandsWindows.newAlertWindow(
                        pid: bound.pid, boundID: bound.id,
                        beforeAppIDs: alertIDsBefore.app, beforePanelServiceIDs: alertIDsBefore.panelService,
                        rows: rowsNow, panelFrame: alertHostFrame
                    ) != nil {
                        return "sheet_opened"
                    }
                    let titleAfterPress = HandsAX.string(bound.window, kAXTitleAttribute)
                    let addressAfterRaw = Self.documentAddress(of: bound)
                    let addressAfterPress: String? = addressAfterRaw.isEmpty ? nil : addressAfterRaw
                    let webAreaNow = web ? (webAreaBefore.flatMap { !HandsAX.isGone($0) ? $0 : nil } ?? Self.webArea(bound.window)) : nil
                    let webURLAfterPress = web ? webAreaNow.flatMap { HandsAX.string($0, "AXURL") } : nil
                    let webTitleAfterPress = web ? webAreaNow.flatMap { HandsAX.string($0, kAXTitleAttribute) } : nil
                    if let navEvidence = HandsObserved.navigationOrTitleEvidence(
                        titleBefore: titleBeforePress,
                        titleAfter: titleAfterPress,
                        addressBefore: addressBeforePress,
                        addressAfter: addressAfterPress,
                        webURLBefore: webURLBeforePress,
                        webURLAfter: webURLAfterPress,
                        webTitleBefore: webTitleBeforePress,
                        webTitleAfter: webTitleAfterPress
                    ) {
                        return navEvidence
                    }
                    return nil
                }
                // An explicit check has its own receiver, pinned by run before dispatch.
                let evidence = step["expect"] != nil || Self.opensMenu(step, node) ? readReceiver() : settle.reconcile(readReceiver)
                guard pressed || evidence != nil || settle.changed else { return Outcome(status: "failed", stop: "step_failed") }
                if let panel = bound.panel, CFEqual(panel.save, node.element) || CFEqual(panel.cancel, node.element) {
                    let isSave = CFEqual(panel.save, node.element)
                    var openedAlert = isSave && evidence == "sheet_opened"
                    var dismissed = panel.dismissed(bound)
                    if !openedAlert && !dismissed {
                        _ = awaitDismissal(deadline: isSave ? 0.80 : 0.45, settle: settle) {
                            if isSave, readReceiver() == "sheet_opened" {
                                openedAlert = true
                                return true
                            }
                            if panel.dismissed(bound) {
                                dismissed = true
                                return true
                            }
                            return false
                        }
                    }
                    // On timeout or cannotComplete, re-check positive modal evidence one final time;
                    // never fabricate `sheet_opened` from unreadable panel state alone.
                    if isSave, !openedAlert, !dismissed,
                       pressAction.timedOut || pressAction.error == .cannotComplete,
                       readReceiver() == "sheet_opened" {
                        openedAlert = true
                    }
                    let saveAfter = dismissed && isSave ? HandsObserved.DocumentSaveState.read(window: bound.window) : nil
                    let docAfter = dismissed && isSave ? (HandsAX.string(bound.window, "AXDocument") ?? "") : ""
                    if let confirmed = HandsObserved.saveSheetPressOutcome(
                        isSaveButton: isSave,
                        openedNestedAlert: openedAlert,
                        sheetDismissed: dismissed,
                        saveBefore: saveStateBeforePress,
                        saveAfter: saveAfter,
                        docBefore: docPathBeforePress,
                        docAfter: docAfter
                    ) {
                        if isSave, ["document_saved", "title_changed", "sheet_closed"].contains(confirmed.evidence) {
                            desktop.clearDirtyByAgent(bound.id)
                        }
                        return Outcome(effect: "confirmed", evidence: confirmed.evidence, verification: confirmed.verification)
                    }
                    return Outcome(effect: "sent", verification: "dispatch_only")
                }
                if let attached = bound.attachedSheet, node.role == "button",
                   evidence == nil || evidence == "window_closed" {
                    var openedAlert = false
                    var dismissed = evidence == "window_closed" || attached.dismissed(bound)
                    if !dismissed {
                        _ = awaitDismissal(deadline: 0.80, settle: settle) {
                            if readReceiver() == "sheet_opened" {
                                openedAlert = true
                                return true
                            }
                            if attached.dismissed(bound) {
                                dismissed = true
                                return true
                            }
                            return false
                        }
                    }
                    let saveAfter = dismissed ? HandsObserved.DocumentSaveState.read(window: bound.window) : nil
                    let docAfter = dismissed ? (HandsAX.string(bound.window, "AXDocument") ?? "") : ""
                    let label = node.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let isSaveButton = ["save", "export", "replace"].contains(label)
                    if let confirmed = HandsObserved.saveSheetPressOutcome(
                        isSaveButton: isSaveButton,
                        openedNestedAlert: openedAlert,
                        sheetDismissed: dismissed,
                        saveBefore: saveStateBeforePress,
                        saveAfter: saveAfter,
                        docBefore: docPathBeforePress,
                        docAfter: docAfter
                    ) {
                        if isSaveButton,
                           ["document_saved", "title_changed", "sheet_closed"].contains(confirmed.evidence) {
                            desktop.clearDirtyByAgent(bound.id)
                        }
                        return Outcome(effect: "confirmed", evidence: confirmed.evidence, verification: confirmed.verification)
                    }
                } else if evidence == nil, node.role == "button", allowStandaloneDismissal {
                        var openedAlert = false
                        var dismissed = isStandaloneWindowDismissed(bound)
                        if !dismissed {
                            _ = awaitDismissal(deadline: 0.65, settle: settle) {
                                if readReceiver() == "sheet_opened" {
                                    openedAlert = true
                                    return true
                                }
                                if self.isStandaloneWindowDismissed(bound) {
                                    dismissed = true
                                    return true
                                }
                                return false
                            }
                        }
                        if let confirmed = HandsObserved.saveButtonEvidence(
                            isSaveButton: true, openedNestedAlert: openedAlert, sheetDismissed: dismissed
                        ) {
                            return Outcome(effect: "confirmed", evidence: confirmed)
                        }
                }
                var result = Outcome.read(evidence, otherwise: "unverified")
                if !web, let childFocus = keyboardFocus(bound),
                   HandsWindows.isInsideOwnedChild(childFocus, of: bound, allowUnobservedSheets: false) {
                    result.focus = childFocus
                }
                return result
            }
            gate.backgroundWork(in: nil)
            if gate.recentInput, gate.pauseByYou(.pointer) { return Outcome(status: "not_run", interrupted: true) }
            if web, ["checkbox", "switch"].contains(node.role) {
                guard gate.observe().pauses == pauses else { return Outcome(status: "failed", stop: "target_changed") }
                return changeChoice(node, to: node.checked.map { !$0 }, in: bound, settle: settle, quiet: settleTime, pointer: true, checkApproval: checkApproval)
            }
            return click(node, bound: bound, settle: settle, quiet: settleTime, webPauses: web ? pauses : nil,
                         checkApproval: checkApproval, approvedButton: approvedButton)
        case "fill":
            guard let node else { return Outcome(status: "failed", stop: "not_found") }
            let filled = fill(step.string("text"), into: node, bound: bound, settle: settle, quiet: settleTime,
                              formatted: expectedEdit(step, editor: node.element, bound: bound), checkApproval: checkApproval)
            return editorResult(filled, field: node, in: bound)
        case "type", "key":
            guard let destination, let current = keyboardFocus(bound), CFEqual(current, destination.focused),
                  owns(destination.target, in: bound), Self.selectedRange(destination.target) == destination.range,
                  node.map({ CFEqual($0.element, destination.target) }) ?? true else {
                return focusFailure(bound, "The field or selection changed before dispatch. Nothing was sent for this step.")
            }
            let element = destination.target
            if node != nil, !CFEqual(current, element) {
                guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
                AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            guard let focusedBefore = awaitFocus(element, bound: bound, settle: settle), let field = HandsAX.node(focusedBefore) else {
                return focusFailure(bound)
            }
            if field.secure || node?.secure == true { return Outcome(status: "not_run", stop: "secure_field") }
            let mine = stateLock.withLock { stepSelection }
            if let blocked = selectionGuard(step, element: focusedBefore, selection: mine) {
                return Outcome(status: "failed", stop: blocked.reason, detail: blocked.detail)
            }
            if verb == "type" {
                if let blocked = Self.componentGuard(node ?? field) ?? checkApproval() { return blocked }
                var typed = insert(step.string("text"), into: field, bound: bound, settle: settle, quiet: settleTime,
                                   formatted: expectedEdit(step, editor: focusedBefore, bound: bound))
                if typed.status == "ok", let liveFocus = keyboardFocus(bound),
                   !CFEqual(liveFocus, focusedBefore),
                   HandsWindows.isInsideOwnedChild(liveFocus, of: bound, allowUnobservedSheets: false),
                   let editorNode = HandsAX.node(liveFocus), !editorNode.secure, !editorNode.refuses,
                   ["textbox", "searchbox", "combobox"].contains(editorNode.role) {
                    typed.focus = liveFocus
                } else {
                    typed.focus = focusedBefore
                }
                return editorResult(typed, field: field, in: bound)
            }
            let key = step.string("key")
            guard let (code, flags) = HandsSynthetic.parse(key),
                  let down = synthetic.key(code, down: true, flags: flags),
                  let up = synthetic.key(code, down: false, flags: flags) else { return Outcome(status: "failed", stop: "step_failed") }
            guard canPost else { return Outcome(status: "failed", stop: "needs_accessibility") }
            // Return can hand focus back to the original page and change its
            // title even when the edited address never loaded.
            let toolbarReturn = key == "Enter" && Self.browserToolbar(field, bundle: bound.bundle)
            let escapeMenus = key == "Escape" && Self.webBrowsers.contains(bound.bundle)
                ? menuWatch.menus(pid: bound.pid) : []
            let dismissing = focusedPageMenu(in: escapeMenus, focus: focusedBefore, bound: bound)
            let chord = HandsRules.chord(key)
            let openingTab = chord == HandsRules.chord("Meta+t")
            let tabKey = Self.webBrowsers.contains(bound.bundle) && (openingTab || chord == HandsRules.chord("Meta+w"))
            var tabsBefore: BrowserTabs?
            if tabKey {
                // Safari can attach its first tab group after activation.
                // Wait only for observation, never repeat a shortcut.
                let deadline = ProcessInfo.processInfo.systemUptime + 1.0
                let stamp = gate.inputStamp
                repeat {
                    guard gate.isRunning, !gate.recentInput, gate.inputStamp == stamp, keyboardWindow(bound) else {
                        return focusFailure(bound, "Input changed while reading the tab strip. Nothing was sent.")
                    }
                    tabsBefore = BrowserTabs.read(bound)
                    if tabsBefore != nil { break }
                    settle.wait(quiet: 0.04, cap: 0.1)
                } while ProcessInfo.processInfo.systemUptime < deadline
            }
            let range = Self.selectedRange(focusedBefore)
            var before = HandsObserved.read(pid: bound.pid, window: bound.window)
            // The number of windows in the process can change for unrelated reasons.
            before.windows = nil
            before.selection = range
            let isCopyShortcut = chord == HandsRules.chord("Meta+c") || chord == HandsRules.chord("Meta+x")
            // Read-only pasteboard generation counter (never reads or writes clipboard contents).
            let pasteboardBefore = isCopyShortcut ? NSPasteboard.general.changeCount : nil
            let sheetsBeforeKey = HandsWindows.sheetElements(of: bound.window).count
            let modalsBeforeKey = modalCount(bound)
            let focusedWindowBeforeKey = HandsAX.focusedWindow(pid: bound.pid).flatMap(HandsAX.windowID)
            let isFinderOpen = bound.bundle == "com.apple.finder" && chord == HandsRules.chord("Meta+ArrowDown")
            let isStandaloneGoToFolder = bound.panel == nil && isGoToFolderTarget(bound, focused: field)
            let isStandalonePanel = bound.panel == nil && !isStandaloneGoToFolder && isStandaloneFilePanel(bound)
            let isXpcPanelTarget = bound.panel == nil && (isStandaloneGoToFolder || isStandalonePanel || hasPanelServiceCompanion(bound))
            let isGoToShortcut = (bound.bundle == "com.apple.finder" || isXpcPanelTarget) && bound.panel == nil && chord == SavePanel.goToFolder
            let isSaveKey = chord == HandsRules.chord("Meta+s")
            let saveBefore = isSaveKey ? HandsObserved.DocumentSaveState.read(window: bound.window) : nil
            let addressBefore = (toolbarReturn || isFinderOpen) ? Self.documentAddress(of: bound) : ""
            let currentSelectedRow = Self.finderSelectedItem(from: focusedBefore, in: bound)?.item ?? Self.selectedRow(focusedBefore)
            let sameRow = destination.row.map { prev in
                currentSelectedRow.map { Self.finderSameItem(prev, $0) } == true
            } ?? (currentSelectedRow == nil)
            if HandsKeys.split(key).base == "Enter", !sameRow {
                return focusFailure(bound, "The selected item changed before Return.")
            }
            if let item = destination.item, !item.selected(in: bound) {
                return focusFailure(bound, "The Finder selection changed. Nothing was sent.")
            }
            guard Self.selectedRange(focusedBefore) == range else { return focusFailure(bound) }
            if let failure = inputBlocker(focusedBefore, bound, escape: key == "Escape") { return failure }
            if key == "Escape", let panel = bound.panel, panel.location == nil {
                // AppKit can direct a posted Escape to the document behind a remote
                // panel. Invoke exactly its Cancel button, once, and observe dismissal.
                guard let cancel = HandsAX.node(panel.cancel), !cancel.refuses,
                      gate.isRunning, !gate.recentInput, keyboardWindow(bound) else { return focusFailure(bound) }
                let cancelAction = HandsAX.performActionResult(
                    panel.cancel,
                    kAXPressAction as CFString,
                    timeout: 1.5,
                    abort: { [gate] in gate.isStopped }
                )
                if cancelAction.aborted { return Outcome(status: "unknown", interrupted: true) }
                settle.wait(quiet: settleTime)
                return awaitDismissal(deadline: 0.45, settle: settle, check: { panel.dismissed(bound) })
                    ? Outcome(effect: "confirmed", evidence: "window_closed")
                    : Outcome(effect: "sent", verification: "dispatch_only")
            }
            // AppKit routes opening Go to Folder and navigating/confirming/dismissing
            // XPC-backed Open/Save panels and Go to Folder popovers through the front
            // responder chain (HID tap). Never use this for text or Return in the parent
            // Save sheet. Do not retry via another route.
            var recipient: pid_t? = bound.pid
            if shouldRouteKeyViaHID(key, bound: bound, field: field,
                                    isGoToFolder: isStandaloneGoToFolder, hasPanelCompanion: isXpcPanelTarget,
                                    standaloneFilePanel: isStandalonePanel) {
                let menusClear = key == "Escape" || (HandsAX.openMenus(pid: bound.pid).isEmpty && menuWatch.menus(pid: bound.pid).isEmpty)
                guard let mark = destination.panelShortcut, keyboardWindow(bound), menusClear else {
                    return focusFailure(bound)
                }
                if let panel = bound.panel {
                    if panel.location != nil, let path = mark.folder {
                        guard let now = Self.readBack(panel.field),
                              now.utf8.elementsEqual(path.utf8), Self.selectedRange(panel.field) == destination.range else {
                            return focusFailure(bound, "The folder path or selection changed. Nothing was sent.")
                        }
                    }
                    guard HandsAX.focusedWindow(pid: bound.pid).map({ CFEqual($0, panel.location ?? panel.sheet) }) == true,
                          HandsAX.focusedElement(pid: bound.pid).map({ CFEqual($0, panel.field) }) == true else {
                        return focusFailure(bound)
                    }
                } else {
                    if let path = mark.folder {
                        guard let now = Self.readBack(focusedBefore),
                              now.utf8.elementsEqual(path.utf8), Self.selectedRange(focusedBefore) == destination.range else {
                            return focusFailure(bound, "The folder path or selection changed. Nothing was sent.")
                        }
                    }
                    let windowMatches: Bool
                    if let attached = bound.attachedSheet {
                        windowMatches = attached.current(bound)
                    } else {
                        windowMatches = HandsAX.focusedWindow(pid: bound.pid).map {
                            CFEqual($0, bound.window) || HandsAX.windowID($0) == bound.id
                        } == true
                    }
                    guard windowMatches,
                          keyboardFocus(bound).map({ CFEqual($0, focusedBefore) }) == true else {
                        return focusFailure(bound)
                    }
                }
                guard frontmostMatches(bound),
                      takeover.isActive, !HandsGuard.secureInputOn,
                      gate.inputStamp == mark.input, gate.observe().pauses == mark.pauses,
                      gate.isRunning, !gate.recentInput else { return focusFailure(bound) }
                recipient = nil
            }
            let finderRenameSnapshot: (beforeName: String, editedText: String, list: AXUIElement?, row: AXUIElement?)? = {
                guard bound.bundle == "com.apple.finder", bound.attachedSheet == nil, bound.panel == nil,
                      key == "Enter", field.role == "textbox",
                      HandsAX.string(bound.window, kAXRoleAttribute) == "AXWindow",
                      HandsAX.string(bound.window, kAXSubroleAttribute) == "AXStandardWindow" else { return nil }
                let editor = stateLock.withLock { finderEditor }
                let edited = Self.readBack(focusedBefore)?.trimmingCharacters(in: .newlines) ?? ""
                return (editor?.item.name ?? "", edited, editor?.item.list, editor?.item.row)
            }()
            if let failure = checkApproval() { return failure }
            if let blocked = inputBlocker(focusedBefore, bound, escape: key == "Escape") { return blocked }
            post(down, pid: recipient)
            // A press already sent gets its release, whatever happens in between.
            post(up, pid: recipient)
            // Safari rebuilds the suggestion list when a selection
            // collapses. Let that finish before checking the next step.
            let movesCaret = bound.bundle == "com.apple.Safari" && key == "ArrowRight" &&
                Self.browserToolbar(field, bundle: bound.bundle)
            settle.wait(quiet: movesCaret ? max(settleTime, 0.15) : settleTime)
            if let (entry, page) = dismissing { checkDismissal(entry, page: page, in: bound) }
            if !escapeMenus.isEmpty {
                // Chrome can retain the native menu's frame after Escape. Keep the
                // observer alive for its close event before this plan tears it down.
                // A timeout leaves the menu blocking input. Never resend Escape.
                let deadline = ProcessInfo.processInfo.systemUptime + 0.5
                while gate.isRunning, ProcessInfo.processInfo.systemUptime < deadline,
                      menuWatch.stillOpen(escapeMenus) {
                    settle.wait(quiet: 0.02, cap: 0.04)
                }
            }
            var openedNestedPicker = false
            var openedSeparatePicker = false
            if let mark = destination.panelShortcut, let panel = bound.panel, HandsRules.chord(key) == SavePanel.goToFolder {
                openedNestedPicker = observeFolderPicker(bound, input: mark.input, pauses: mark.pauses, settle: settle)
                if !openedNestedPicker {
                    let sheetID = HandsAX.windowID(panel.sheet)
                    if let active = HandsAX.focusedWindow(pid: bound.pid),
                       HandsAX.string(active, kAXRoleAttribute) != "AXSheet",
                       let activeID = HandsAX.windowID(active),
                       activeID != bound.id, activeID != sheetID,
                       !CFEqual(active, bound.window), !CFEqual(active, panel.sheet) {
                        openedSeparatePicker = true
                    }
                }
            }
            if tabKey {
                return tabResult(bound, opening: openingTab, before: tabsBefore, previous: focusedBefore)
            }
            if let pasteboardBefore, NSPasteboard.general.changeCount != pasteboardBefore {
                return Outcome(effect: "confirmed", evidence: "clipboard_changed", focus: focusedBefore)
            }
            if isGoToShortcut {
                let deadline = ProcessInfo.processInfo.systemUptime + 0.45
                while gate.isRunning, !gate.recentInput {
                    if HandsWindows.sheetElements(of: bound.window).count > sheetsBeforeKey || modalCount(bound) > modalsBeforeKey {
                        return Outcome(effect: "confirmed", evidence: "sheet_opened", focus: focusedBefore)
                    }
                    if let active = HandsAX.focusedWindow(pid: bound.pid),
                       let activeID = HandsAX.windowID(active),
                       activeID != bound.id,
                       activeID != focusedWindowBeforeKey,
                       activeID != bound.attachedSheet?.windowID {
                        return Outcome(effect: "confirmed", evidence: "sheet_opened", focus: focusedBefore)
                    }
                    if !isStandaloneGoToFolder,
                       let nowFocused = HandsAX.focusedElement(pid: bound.pid),
                       let nowNode = HandsAX.node(nowFocused),
                       Self.isGoToFolderContext(windowTitle: "", fieldName: nowNode.name,
                                                fieldIdentifier: nowNode.identifier, fieldRole: nowNode.role) {
                        return Outcome(effect: "confirmed", evidence: "sheet_opened", focus: nowFocused)
                    }
                    guard ProcessInfo.processInfo.systemUptime < deadline else { break }
                    settle.wait(quiet: 0.02, cap: 0.04)
                }
            }
            if toolbarReturn || isFinderOpen {
                let deadline = ProcessInfo.processInfo.systemUptime + 0.6
                while gate.isRunning, !gate.recentInput {
                    let addressNow = Self.documentAddress(of: bound)
                    if !addressBefore.isEmpty && !addressNow.isEmpty && addressNow != addressBefore {
                        return Outcome(effect: "confirmed", evidence: "title_changed", focus: keyboardFocus(bound) ?? focusedBefore)
                    }
                    if isFinderOpen, let beforeTitle = before.title, !beforeTitle.isEmpty,
                       let titleNow = HandsAX.string(bound.window, kAXTitleAttribute),
                       !titleNow.isEmpty, titleNow != beforeTitle {
                        return Outcome(effect: "confirmed", evidence: "title_changed", focus: keyboardFocus(bound) ?? focusedBefore)
                    }
                    guard ProcessInfo.processInfo.systemUptime < deadline else { break }
                    settle.wait(quiet: 0.03, cap: 0.05)
                }
            }
            // Confirmed only by a change Foveo can read; a key on a canvas is honestly just sent.
            var after = HandsObserved.read(pid: bound.pid, window: bound.window)
            if bound.bundle == "com.apple.finder", HandsRules.chord(key) == HandsRules.chord("Meta+d") {
                return Outcome(effect: "sent", verification: "dispatch_only")
            }
            if let panel = bound.panel, ["Enter", "Return"].contains(key) || HandsRules.chord(key) == SavePanel.goToFolder {
                if openedNestedPicker || openedSeparatePicker {
                    return Outcome(effect: "confirmed", evidence: "sheet_opened")
                }
                if panel.location != nil, ["Enter", "Return"].contains(key),
                   awaitDismissal(deadline: 0.45, settle: settle, check: { panel.dismissed(bound) }) {
                    return Outcome(effect: "confirmed", evidence: "window_closed")
                }
                return Outcome(effect: "sent", verification: "dispatch_only")
            }
            if let panel = bound.panel, key == "Escape" {
                return awaitDismissal(deadline: 0.45, settle: settle, check: { panel.dismissed(bound) })
                    ? Outcome(effect: "confirmed", evidence: "window_closed")
                    : Outcome(effect: "sent", verification: "dispatch_only")
            }
            if let attached = bound.attachedSheet, ["Enter", "Return", "Escape"].contains(HandsKeys.split(key).base),
               awaitDismissal(deadline: 0.45, settle: settle, check: { attached.dismissed(bound) }) {
                return Outcome(effect: "confirmed", evidence: "window_closed")
            }
            if bound.panel == nil, bound.attachedSheet == nil,
               (isStandaloneGoToFolder || isXpcPanelTarget),
               ["Enter", "Return", "Escape"].contains(HandsKeys.split(key).base),
               awaitDismissal(deadline: 0.5, settle: settle, check: { self.isStandaloneWindowDismissed(bound) }) {
                return Outcome(effect: "confirmed", evidence: "window_closed")
            }
            if key == "Enter", let item = destination.item { return beginRename(item, in: bound) }
            if bound.bundle == "com.apple.finder", bound.attachedSheet == nil, bound.panel == nil,
               HandsAX.string(bound.window, kAXRoleAttribute) == "AXWindow",
               HandsAX.string(bound.window, kAXSubroleAttribute) == "AXStandardWindow",
               ["Enter", "Escape"].contains(key), field.role == "textbox" {
                stateLock.withLock { finderEditor = nil }
                if key == "Enter", let snap = finderRenameSnapshot, !snap.editedText.isEmpty {
                    let deadline = ProcessInfo.processInfo.systemUptime + 0.45
                    while gate.isRunning, !gate.recentInput {
                        let editorGone = HandsAX.isGone(focusedBefore)
                            || HandsAX.focusedElement(pid: bound.pid).map { !CFEqual($0, focusedBefore) } == true
                        if editorGone {
                            let observedName: String? = {
                                if let row = snap.row, let found = Self.finderItemLabel(row)?.name,
                                   Self.finderRenameValueMatches(editorValue: snap.editedText, itemName: found) {
                                    return found
                                }
                                if let list = snap.list,
                                   let selected = Self.finderSingleSelected(in: list),
                                   let found = Self.finderItemLabel(selected)?.name {
                                    return found
                                }
                                if let sel = Self.finderSelectedItem(from: bound.window, in: bound),
                                   let found = Self.finderItemLabel(sel.item)?.name {
                                    return found
                                }
                                return nil
                            }()
                            if Self.finderRenameCommitConfirmed(
                                beforeName: snap.beforeName,
                                editedText: snap.editedText,
                                editorClosed: true,
                                observedItemName: observedName
                            ) {
                                return Outcome(effect: "confirmed", evidence: "value_changed", focus: keyboardFocus(bound) ?? focusedBefore)
                            }
                        }
                        guard ProcessInfo.processInfo.systemUptime < deadline else { break }
                        settle.wait(quiet: 0.02, cap: 0.04)
                    }
                }
                return Outcome(effect: "sent", verification: "dispatch_only")
            }
            if Self.webBrowsers.contains(bound.bundle), chord == HandsRules.chord("Meta+l") {
                // A new tab can publish a temporary field before its toolbar
                // settles. Pin the same editor and insertion range across two
                // reads. Never refocus a window or send the shortcut again.
                let end = ProcessInfo.processInfo.systemUptime + 0.9
                var previous: (element: AXUIElement, range: String)?
                repeat {
                    guard gate.isRunning, !gate.recentInput, keyboardWindow(bound) else { break }
                    if let focus = keyboardFocus(bound), let address = HandsAX.node(focus),
                       Self.browserToolbar(address, bundle: bound.bundle), !address.secure, !address.refuses,
                       let range = Self.selectedRange(focus) {
                        if let previous, CFEqual(previous.element, focus), previous.range == range {
                            if !CFEqual(focusedBefore, focus) {
                                return Outcome(effect: "confirmed", evidence: "focus_changed", focus: focus)
                            }
                            if let old = before.selection, old != range {
                                return Outcome(effect: "confirmed", evidence: "selection_changed", focus: focus)
                            }
                            return Outcome(effect: "sent", verification: "dispatch_only", focus: focus)
                        }
                        previous = (focus, range)
                    } else { previous = nil }
                    Thread.sleep(forTimeInterval: 0.05)
                } while ProcessInfo.processInfo.systemUptime < end
                var moved = focusFailure(bound, "The address shortcut was sent but the toolbar field did not settle. Check the address bar before typing.")
                moved.effect = "sent"
                moved.verification = "focus_moved"
                return moved
            }
            let nextFocus = keyboardFocus(bound)
            if bound.bundle == "com.apple.finder", chord == HandsRules.chord("Meta+2"),
               let nextFocus, let role = HandsAX.string(nextFocus, kAXRoleAttribute),
               ["AXTable", "AXOutline", "AXList"].contains(role) {
                var list = Outcome(effect: "sent", verification: "dispatch_only")
                list.focus = nextFocus
                return list
            }
            // A Save can replace the editor or move focus. The key has already gone out.
            // Neither a changed title nor a new responder proves persistence on disk,
            // though opening a Save sheet/dialog is direct observable evidence.
            let save = isSaveKey
            if save, HandsWindows.sheetElements(of: bound.window).count > sheetsBeforeKey || modalCount(bound) > modalsBeforeKey {
                return Outcome(effect: "confirmed", evidence: "sheet_opened", focus: focusedBefore)
            }
            if save, let saveBefore, !HandsAX.isGone(bound.window),
               saveBefore.edited == true || saveBefore.editedBadge == true
                   || saveBefore.title?.lowercased().contains("edited") == true
                   || (saveBefore.documentReadOK && saveBefore.document == nil) {
                let deadline = ProcessInfo.processInfo.systemUptime + 0.45
                while gate.isRunning, !gate.recentInput {
                    let saveAfter = HandsObserved.DocumentSaveState.read(window: bound.window)
                    if let evidence = HandsObserved.DocumentSaveState.confirmedSave(before: saveBefore, after: saveAfter) {
                        desktop.clearDirtyByAgent(bound.id)
                        return Outcome(effect: "confirmed", evidence: evidence, focus: nextFocus ?? focusedBefore)
                    }
                    if HandsWindows.sheetElements(of: bound.window).count > sheetsBeforeKey || modalCount(bound) > modalsBeforeKey {
                        return Outcome(effect: "confirmed", evidence: "sheet_opened", focus: focusedBefore)
                    }
                    guard ProcessInfo.processInfo.systemUptime < deadline else { break }
                    settle.wait(quiet: 0.03, cap: 0.05)
                }
            }
            func movedAfterDispatch() -> Outcome {
                var moved = focusFailure(bound, "The key was sent before focus moved. Inspect its effect before continuing.")
                moved.effect = "sent"
                moved.verification = "focus_moved"
                if save {
                    moved.status = "ok"
                    moved.stop = nil
                }
                return moved
            }
            // A key may open a sheet or close the bound document. The outer loop handles
            // those transitions. A sibling's changed value is never evidence for a key.
            guard let nextFocus else {
                if !Self.closes(step, node), !HandsAX.isGone(bound.window), HandsWindows.sheetElements(of: bound.window).isEmpty,
                   save || HandsAX.focusedWindow(pid: bound.pid).map({ !CFEqual($0, bound.window) }) == true {
                    return movedAfterDispatch()
                }
                var sent = Outcome(effect: "sent", verification: save || toolbarReturn ? "dispatch_only" : nil)
                sent.focus = focusedBefore
                return sent
            }
            // Text a key took away that it was never meant to (Enter over a selected heading), or a text field a
            // typed character took away: stop, and say so.
            let fieldGone = HandsKeys.types(key) && before.focusRole == "textbox" && HandsAX.isGone(focusedBefore)
            // The plan's own selection, typed over: the text may shrink by what was selected, less what went in.
            let replaced = mine.flatMap { CFEqual(focusedBefore, $0.element) ? $0.length : nil } ?? 0
            if HandsObserved.removedText(before: before, after: after, key: key, replacing: replaced, bundle: bound.bundle) || fieldGone {
                let lost = fieldGone ? "removed the text field it typed in" : "took \((before.valueCount ?? 0) - (after.valueCount ?? 0)) characters out of the text"
                return Outcome(status: "failed", effect: "removed_text", stop: "removed_text",
                               detail: "\(key) \(lost). Undo may bring it back.", interrupted: !gate.isRunning)
            }
            if CFEqual(nextFocus, focusedBefore) { after.selection = Self.selectedRange(nextFocus) }
            var out = save || toolbarReturn ? Outcome(effect: "sent", verification: "dispatch_only")
                : Outcome.read(HandsObserved.evidence(before: before, after: after), interrupted: !gate.isRunning)
            // Do not adopt another document (or another selection) as the next key's destination.
            // Tab and Return can intentionally move focus within this same window; typing a trigger
            // key (e.g. `=` in Numbers) can intentionally move focus into an owned inline child editor,
            // and Cmd+F in a browser moves focus into its Find bar.
            let baseKey = HandsKeys.split(key).base
            let inBrowser = Self.webBrowsers.contains(bound.bundle) || isChromium(bound.pid)
            let browserFindFocus: Bool = {
                guard HandsKeys.focusesAndSelects(key, inBrowser: inBrowser),
                      !CFEqual(nextFocus, focusedBefore),
                      let nextNode = HandsAX.node(nextFocus), !nextNode.secure, !nextNode.refuses else {
                    return false
                }
                return Self.browserChrome(nextNode, bundle: bound.bundle)
                    || (isChromium(bound.pid) && ["textbox", "searchbox", "combobox"].contains(nextNode.role) && !Self.inWebArea(nextFocus))
            }()
            let ownedChildEditorTransition: Bool = {
                guard !CFEqual(nextFocus, focusedBefore),
                      let nextNode = HandsAX.node(nextFocus), !nextNode.secure, !nextNode.refuses,
                      ["textbox", "searchbox", "combobox"].contains(nextNode.role) else {
                    return false
                }
                return HandsWindows.isInsideOwnedChild(nextFocus, of: bound, allowUnobservedSheets: false)
            }()
            let navigation = ["Tab", "Enter", "Return", "Escape"].contains(baseKey)
                || ((isStandaloneGoToFolder || bound.panel?.location != nil) && ["ArrowUp", "ArrowDown"].contains(baseKey))
                || browserFindFocus
                || ownedChildEditorTransition
            if let row = destination.row, !CFEqual(nextFocus, focusedBefore), !HandsAX.isInside(nextFocus, row) {
                return movedAfterDispatch()
            }
            if !navigation && !CFEqual(nextFocus, focusedBefore) {
                return movedAfterDispatch()
            }
            if out.evidence == "value_changed" { out = editorResult(out, field: field, in: bound) }
            out.focus = navigation ? nextFocus : focusedBefore
            return out
        case "select":
            guard let node else { return Outcome(status: "failed", stop: "not_found") }
            return select(step.string("option"), in: node, bound: bound, settle: settle, quiet: settleTime, checkApproval: checkApproval)
        case "toggle":
            guard let node else { return Outcome(status: "failed", stop: "not_found") }
            let on = step["on"] as? Bool ?? true
            guard let current = currentChoice(node, in: bound) else { return Outcome(status: "failed", stop: "target_changed") }
            guard let before = current.checked else {
                if ["checkbox", "radio", "switch"].contains(current.role) {
                    return Outcome(status: "failed", stop: "not_supported",
                                   detail: "The control did not expose an on or off state. Nothing was pressed. Check the visible state before requesting a single press, then verify the result in the page.")
                }
                return Outcome(status: "failed", stop: "not_toggle")
            }
            if before == on { return Outcome(effect: "confirmed") }
            guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
            if node.role == "radio", !on { return Outcome(status: "failed", stop: "not_toggle", detail: "A radio button is turned off by choosing another one.") }
            return changeChoice(current, to: on, in: bound, settle: settle, quiet: settleTime, checkApproval: checkApproval)
        case "scroll":
            if let node, step["by"] == nil {
                return reveal(node, in: bound, settle: settle, quiet: settleTime)
            }
            let by = step.string("by")
            if Self.pagesDocument(step), Self.webBrowsers.contains(bound.bundle) {
                return scrollPage(down: by != "page_up", bound: bound, settle: settle, quiet: settleTime)
            }
            return scroll(by, in: node?.element ?? bound.window, bound: bound, settle: settle, quiet: settleTime)
        case "hover":
            guard let node, let frame = node.frame else { return Outcome(status: "failed", stop: "not_found") }
            guard canPost, let move = synthetic.move(to: CGPoint(x: frame.midX, y: frame.midY)) else {
                return Outcome(status: "failed", stop: "needs_accessibility")
            }
            guard gate.isRunning, HandsAX.node(node.element)?.frame == frame else { return Outcome(status: "failed", stop: "target_changed") }
            post(move)
            gate.anchor(CGPoint(x: frame.midX, y: frame.midY))
            settle.wait(quiet: settleTime)
            return Outcome(effect: "sent")
        case "focus":
            guard let node else { return Outcome(status: "failed", stop: "not_found") }
            if node.secure { return Outcome(status: "not_run", stop: "secure_field") }
            AXUIElementSetAttributeValue(node.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            settle.wait(quiet: settleTime)
            // App-local AX focus can be real while a different app owns the
            // keyboard. Never use this weaker check to authorize a key event.
            let local = !Self.inWebArea(node.element) && owns(node.element, in: bound)
                && HandsAX.attribute(node.element, kAXFocusedAttribute) as? Bool == true
                && HandsAX.focusedElement(pid: bound.pid).map { CFEqual($0, node.element) } == true
            var focused = Outcome.read(local || keyboardFocus(bound, matching: node.element) != nil ? "focus_changed" : nil, otherwise: "unverified")
            focused.focus = node.element
            return focused
        case "wait":
            if settle.expired { return Outcome(status: "not_run", stop: "timeout") }
            let limit = min(Double(min(step["ms"] as? Int ?? 10_000, 10_000)) / 1000, settle.remaining)
            let end = ProcessInfo.processInfo.systemUptime + limit
            let until = step["until"] as? JSONObject, gone = step["gone"] as? JSONObject
            while ProcessInfo.processInfo.systemUptime < end {
                guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
                if let until, presence(until, bound) == .present {
                    return settle.expired ? Outcome(status: "not_run", stop: "timeout") : Outcome()
                }
                if let gone, presence(gone, bound) == .absent {
                    return settle.expired ? Outcome(status: "not_run", stop: "timeout") : Outcome()
                }
                let left = end - ProcessInfo.processInfo.systemUptime
                Thread.sleep(forTimeInterval: max(0, min(until == nil && gone == nil ? 0.02 : 0.1, left)))
            }
            if settle.expired { return Outcome(status: "not_run", stop: "timeout") }
            // A wait and a check act on nothing: ok says it held, and there is no effect to report.
            return until == nil && gone == nil ? Outcome() : Outcome(status: "failed", stop: "wait_timeout")
        case "assert":
            let checked = checking(step["expect"] as? JSONObject ?? [:], node: node, bound: bound, expires: settle.planEnd)
            if checked.interrupted { return Outcome(status: "not_run", interrupted: true) }
            if settle.expired { return Outcome(status: "not_run", stop: "timeout") }
            if let failed = checked.failed {
                return Outcome(status: "failed", stop: "assert_failed", detail: failed)
            }
            return Outcome()
        case "click_at", "drag", "stroke":
            return gesture(step, bound: bound, settle: settle, quiet: settleTime, checkApproval: checkApproval)
        case "select_text":
            guard let node else { return Outcome(status: "failed", stop: "not_found") }
            return selectText(step, in: node, bound: bound, settle: settle, quiet: settleTime)
        default:
            return Outcome(status: "failed", stop: "not_supported")
        }
    }
}
