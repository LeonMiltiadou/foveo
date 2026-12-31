import AppKit
import ApplicationServices

extension HandsMacExecutor {
    /// Native checkboxes and popups use direct Accessibility actions in the
    /// same sheets and palettes a look can address. Web and editable controls
    /// still require the document itself because they can receive keystrokes.
    func currentChoice(_ node: HandsNode, in bound: Bound) -> HandsNode? {
        guard HandsAX.windowID(bound.window) == bound.id, HandsAX.pid(node.element) == bound.pid else { return nil }
        if !HandsAX.belongs(node.element, to: bound.window) {
            guard ["AXCheckBox", "AXRadioButton", "AXPopUpButton"].contains(node.axRole),
                  !Self.inWebArea(node.element), belongs(node.element, to: bound) else { return nil }
        }
        guard let fresh = HandsAX.node(node.element), fresh.fingerprint == node.fingerprint,
              !fresh.refuses, !fresh.secure else { return nil }
        return fresh
    }

    /// Re-rendering a checkbox can destroy the AX object synchronously.
    /// A replacement is evidence only, never a new destination for input.
    func changeChoice(_ node: HandsNode, to desired: Bool?, in bound: Bound,
                              settle: HandsSettle, quiet: TimeInterval, pointer: Bool = false,
                              checkApproval: () -> Outcome?) -> Outcome {
        let stamp = gate.inputStamp
        let pauses = gate.observe().pauses
        func changed(_ message: String, sent: Bool) -> Outcome {
            Outcome(status: "failed", effect: sent ? "sent" : nil, stop: "target_changed",
                    detail: message + (sent ? " One press was sent. Check the result before continuing." : " Nothing was pressed."),
                    verification: sent ? "dispatch_only" : nil)
        }
        let page = Self.webArea(of: node.element)
        // For direct native AX actions the gate already pauses on input to
        // this app. An unrelated key must not interrupt a background toggle.
        let exclusive = pointer || page != nil || Self.webBrowsers.contains(bound.bundle)
        func uninterrupted() -> Bool {
            gate.isRunning && gate.observe().pauses == pauses &&
                (!exclusive || (!gate.recentInput && gate.inputStamp == stamp))
        }
        // Establish uniqueness on the original page before the press. A ref
        // still identifies a specific duplicate, but never a replacement for it.
        let grade = HandsTargets.grader(["role": node.role, "name": node.name, "match": "exact"])
        let pageChoice = page != nil && grade != nil && ["checkbox", "switch"].contains(node.role)
        func matching(_ page: AXUIElement) -> (matches: [HandsNode], partial: Bool) {
            var matches = [HandsNode]()
            var seen = Set<HandsRefs.AXElementKey>()
            let partial = HandsAX.walk(page, budget: 0.18, strict: true, includeOffscreen: true) { item, depth, _ in
                guard matches.count < 2, seen.insert(.init(element: item.element)).inserted else { return false }
                if depth > 0, item.axRole == "AXWebArea" { return false }
                if grade?(item) == .exact { matches.append(item) }
                return true
            }
            return (matches, partial)
        }
        var uniqueBefore = false
        var duplicateBefore = false
        if pageChoice, let page {
            let before = matching(page)
            duplicateBefore = before.matches.count > 1
            uniqueBefore = !before.partial && before.matches.count == 1 && CFEqual(before.matches[0].element, node.element)
        }

        guard let fresh = currentChoice(node, in: bound), fresh.checked == node.checked, uninterrupted() else {
            return changed("The control, its state or focus changed before the press.", sent: false)
        }
        if pointer {
            // Some browsers expose no AXPress. Use the existing guarded click
            // once, then verify the choice rather than the old node vanishing.
            let attempt = click(fresh, bound: bound, settle: settle, quiet: quiet, webPauses: pauses, checkApproval: checkApproval)
            guard attempt.status == "ok", !attempt.interrupted else { return attempt }
        } else {
            if let failure = checkApproval() { return failure }
            guard uninterrupted() else { return changed("Input changed before the press.", sent: false) }
            let actionResult = HandsAX.performActionResult(
                fresh.element,
                kAXPressAction as CFString,
                timeout: 1.5,
                abort: { [gate] in gate.isStopped }
            )
            if actionResult.aborted { return Outcome(status: "unknown", interrupted: true) }
            guard actionResult.mayHaveActed else { return Outcome(status: "failed", stop: "step_failed") }
            settle.wait(quiet: quiet)
        }
        guard uninterrupted() else {
            return changed("Input was interrupted before the state could be checked.", sent: true)
        }
        // A browser may publish the role without a checked value. An explicit
        // press can still be dispatched once, but disappearance is not proof.
        let sent = Outcome(effect: "sent", verification: "dispatch_only")
        // An explicitly addressed duplicate can only vouch for itself.
        // An incomplete search is never evidence that this is such a ref.
        if !pageChoice || duplicateBefore, let current = currentChoice(node, in: bound) {
            guard let desired else { return sent }
            if current.checked == desired { return Outcome(effect: "confirmed", evidence: "checked_changed") }
            // Native controls sometimes publish their new state just after
            // the AX quiet period. Observe the same object without pressing again.
            if page == nil {
                let proof = settle.reconcile {
                    guard uninterrupted(), let next = currentChoice(node, in: bound), next.checked == desired else { return nil }
                    return "checked_changed"
                }
                if let proof { return Outcome(effect: "confirmed", evidence: proof) }
            }
            guard uninterrupted() else {
                return changed("Input was interrupted before the state could be checked.", sent: true)
            }
            return currentChoice(node, in: bound)?.checked == nil ? sent : Outcome(effect: "noop", stop: "noop")
        }
        guard let page, pageChoice, !duplicateBefore, HandsAX.isInside(page, bound.window) else {
            return changed("The original control disappeared or no longer has a unique identity in this document.", sent: true)
        }
        // The old checkbox can answer AX reads while Chromium's deferred
        // accessibility serialization flushes a replacement. Give a still-live
        // original enough quiet time to outlast that throttle, and avoid
        // confirming while the bound page or window is still posting updates
        // (bounding unsettled retries to 2 so pages with continuous unrelated
        // updates still settle instead of looping indefinitely).
        let chromium = isChromium(bound.pid)
        var previous: HandsNode?
        var previousEvents = settle.events
        var previousTitle = HandsAX.string(bound.window, kAXTitleAttribute)
        var unsettledRetries = 0
        for attempt in 0..<6 {
            var settled = true
            if attempt > 0 {
                let original = previous.map { CFEqual($0.element, node.element) } == true
                let waitQuiet: TimeInterval = original ? (chromium ? 0.45 : 0.25) : 0.08
                let waitCap: TimeInterval = original ? (chromium ? 0.85 : 0.45) : 0.25
                settled = settle.wait(quiet: waitQuiet, cap: waitCap)
            }
            guard uninterrupted(), HandsAX.isInside(page, bound.window) else { break }
            let after = matching(page)
            if after.matches.count > 1 { return changed("More than one control now has that name and role.", sent: true) }
            guard !after.partial, let one = after.matches.first, one.fingerprint == node.fingerprint,
                  uniqueBefore || CFEqual(one.element, node.element),
                  let owner = Self.webArea(of: one.element), CFEqual(owner, page),
                  let verified = currentChoice(one, in: bound), uninterrupted() else {
                previous = nil
                previousEvents = settle.events
                previousTitle = HandsAX.string(bound.window, kAXTitleAttribute)
                continue
            }
            let currentEvents = settle.events
            let currentTitle = HandsAX.string(bound.window, kAXTitleAttribute)
            let pageMoved = !settled || (chromium && CFEqual(verified.element, node.element) &&
                                         (currentEvents != previousEvents || currentTitle != previousTitle))
            if let prior = previous, CFEqual(prior.element, verified.element), prior.checked == verified.checked {
                if pageMoved, !settle.expired, unsettledRetries < 2 {
                    unsettledRetries += 1
                    previous = verified
                    previousEvents = currentEvents
                    previousTitle = currentTitle
                    continue
                }
                if pageMoved, settle.expired, CFEqual(verified.element, node.element) {
                    return sent
                }
                guard let desired else { return sent }
                if verified.checked == desired { return Outcome(effect: "confirmed", evidence: "checked_changed") }
            }
            previous = verified
            previousEvents = currentEvents
            previousTitle = currentTitle
        }
        return changed("The replacement did not confirm a unique identity and requested state.", sent: true)
    }

    /// Web AXShowMenu means a context menu. AXPress opens the select's list,
    /// which may be a child or a separate native menu in the browser process.
    private func selectWebOption(_ option: String, in node: HandsNode, bound: Bound,
                                 settle: HandsSettle, quiet: TimeInterval, checkApproval: () -> Outcome?) -> Outcome {
        let changed = Outcome(status: "failed", stop: "target_changed",
                              detail: "The list changed or its owner could not be verified. Check the field before continuing.")
        let wanted = HandsAX.clean(option)
        guard !wanted.isEmpty, wanted.count < 200, let anchor = node.frame, !anchor.isEmpty else {
            return Outcome(status: "failed", stop: "not_supported", detail: "This page does not expose a selectable popup.")
        }
        let pauses = gate.observe().pauses
        let input = gate.inputStamp
        func active() -> Bool {
            let state = gate.observe()
            return state.state == .running && state.pauses == pauses && gate.inputStamp == input
        }
        func control() -> HandsNode? {
            guard active(), keyboardWindow(bound), owns(node.element, in: bound),
                  let current = HandsAX.node(node.element), current.fingerprint == node.fingerprint,
                  current.frame == anchor, !current.refuses, !current.secure else { return nil }
            return current
        }
        func shown(_ menu: AXUIElement) -> Bool {
            guard HandsAX.pid(menu) == bound.pid, let item = HandsAX.node(menu),
                  item.axRole == "AXMenu", let rect = item.frame, !rect.isEmpty else { return false }
            return rect.intersects(anchor.insetBy(dx: -12, dy: -16))
        }
        func popup(_ current: HandsNode) -> AXUIElement? {
            // A browser may expose both a renderer subtree and the native menu
            // actually tracking input. Prefer the latter, anchored to this field.
            let nearby = menusNow(bound).filter { menu in
                shown(menu) && !Self.inWebArea(menu) && (menuWatch.openedByStep(menu, window: bound.id)
                    || HandsAX.attribute(node.element, kAXExpandedAttribute) as? Bool == true)
            }
            if !nearby.isEmpty { return nearby.count == 1 ? nearby[0] : nil }
            let children = current.children.filter(shown)
            return children.count == 1 ? children[0] : nil
        }
        // Use the keyboard ownership check for every menu source. A retained
        // menu in another tab can still overlap the field on screen.
        func beforeOpening() -> Outcome? {
            if let failure = checkApproval() ?? keyboardMenu(bound, includeLastPress: true) { return failure }
            guard let current = control(), current.valueText == node.valueText,
                  !current.children.contains(where: shown),
                  HandsAX.attribute(node.element, kAXExpandedAttribute) as? Bool != true, active() else { return changed }
            return nil
        }
        guard let start = control() else { return focusFailure(bound) }
        // Basic Chromium accessibility can expose a popup's value without
        // advertising AXPress. Pick one route up front, never retry a press.
        if actions(node.element).contains(kAXPressAction as String) {
            if let blocked = beforeOpening() { return blocked }
            guard active(), HandsAX.performActionResult(
                node.element,
                kAXPressAction as CFString,
                timeout: 1.5,
                abort: { [gate] in gate.isStopped }
            ).mayHaveActed else { return changed }
        } else {
            guard node.axRole == "AXPopUpButton", isChromium(bound.pid), canPost,
                  !HandsGuard.secureInputOn, let (code, flags) = HandsSynthetic.parse("Space"),
                  let down = synthetic.key(code, down: true, flags: flags),
                  let up = synthetic.key(code, down: false, flags: flags) else {
                return Outcome(status: "failed", stop: "not_supported", detail: "This field does not expose a popup action.")
            }
            guard active(), !gate.recentInput else { return focusFailure(bound) }
            if !start.focused {
                if let blocked = beforeOpening() { return blocked }
                _ = AXUIElementSetAttributeValue(node.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            let focused = awaitFocus(node.element, bound: bound, settle: settle)
            if let blocked = beforeOpening() { return blocked }
            guard let focused, CFEqual(focused, node.element),
                  let current = control(), current.focused, !gate.recentInput else { return focusFailure(bound) }
            if let blocked = inputBlocker(node.element, bound) { return blocked }
            guard active() else { return changed }
            post(down, pid: bound.pid)
            post(up, pid: bound.pid)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 1.5
        var opened: AXUIElement?
        repeat {
            guard let current = control() else { return changed }
            opened = popup(current)
            if opened == nil { Thread.sleep(forTimeInterval: 0.03) }
        } while opened == nil && ProcessInfo.processInfo.systemUptime < deadline
        guard let menu = opened else {
            return Outcome(status: "failed", stop: "not_visible",
                           detail: "The browser did not expose the list for this field. Check for an open menu before typing.")
        }

        // The native menu can appear before the renderer publishes changes
        // from its opening handlers. Observe that turn before reading options.
        settle.wait(quiet: 0.05, cap: 0.12)

        // Cancel only the popup this step opened. Recheck its identity and
        // the exact keyboard window before any Escape fallback.
        func stillOpen() -> Bool {
            guard let current = control(), let visible = popup(current) else { return false }
            return CFEqual(menu, visible)
        }
        func dismiss(_ outcome: Outcome) -> Outcome {
            guard stillOpen(), active() else { return changed }
            closeMenu(menu, bound: bound, stillOwned: stillOpen)
            // The native menu and the renderer publish dismissal separately.
            // Observe the same field only, without sending a second Escape.
            let deadline = ProcessInfo.processInfo.systemUptime + 0.6
            repeat {
                settle.wait(quiet: max(quiet, 0.08))
                guard let current = control() else { break }
                if popup(current) == nil, HandsAX.attribute(node.element, kAXExpandedAttribute) as? Bool != true,
                   active() { return outcome }
            } while ProcessInfo.processInfo.systemUptime < deadline
            let reason = outcome.detail ?? "The choice could not be completed."
            return Outcome(status: "failed", stop: "target_changed", detail: reason + " Check the open list and dismiss it before typing.")
        }
        func matches(_ value: String) -> Bool { HandsAX.clean(value).caseInsensitiveCompare(wanted) == .orderedSame }
        guard let children = HandsAX.attribute(menu, kAXChildrenAttribute) as? [AXUIElement],
              !children.isEmpty, children.count <= 512 else { return dismiss(changed) }
        var choices = [HandsNode]()
        var previous = false
        let readUntil = ProcessInfo.processInfo.systemUptime + 1
        for child in children {
            guard active(), ProcessInfo.processInfo.systemUptime < readUntil,
                  HandsAX.pid(child) == bound.pid, let item = HandsAX.node(child) else { return dismiss(changed) }
            guard item.axRole == "AXMenuItem" else { continue }
            if let value = node.valueText, !value.isEmpty, item.name == value { previous = true }
            if matches(item.name) { choices.append(item) }
        }
        // A native picker lists the current choice. A nearby command menu does
        // not belong to this field just because it has the requested word.
        guard previous || HandsAX.isInside(menu, node.element) else {
            return dismiss(Outcome(status: "failed", stop: "target_changed",
                                   detail: "The popup did not contain the current choice. No option was pressed."))
        }
        guard choices.count == 1, let item = choices.first else {
            return dismiss(Outcome(status: "failed", stop: choices.isEmpty ? "not_found" : "ambiguous_target",
                                   detail: choices.isEmpty ? "No option has that label." : "More than one option has that label."))
        }
        guard !item.refuses else { return dismiss(Outcome(status: "failed", stop: "disabled")) }
        let supported = actions(item.element)
        guard let action = [kAXPressAction, kAXPickAction].first(where: { supported.contains($0 as String) }) else {
            return dismiss(Outcome(status: "failed", stop: "not_supported", detail: "The browser did not expose an action for that option."))
        }
        if var failure = checkApproval() {
            failure.effect = "sent"
            failure.verification = "dispatch_only"
            failure.detail = "The list opened, but the approval could not be verified. No option was pressed. Check the list before continuing."
            return failure
        }
        guard stillOpen(), let current = control(), current.valueText == node.valueText,
              let fresh = HandsAX.node(item.element), fresh.fingerprint == item.fingerprint, !fresh.refuses,
              let members = HandsAX.attribute(menu, kAXChildrenAttribute) as? [AXUIElement],
              members.elementsEqual(children, by: { CFEqual($0, $1) }),
              HandsAX.attribute(item.element, kAXEnabledAttribute) as? Bool == true,
              active() else { return dismiss(changed) }
        let pressedAction = HandsAX.performActionResult(
            item.element,
            action as CFString,
            timeout: 1.5,
            abort: { [gate] in gate.isStopped }
        )
        let pressed = pressedAction.error
        // A native popup can keep tracking through its dismissal animation.
        // Wait for both the menu to close and the page to publish the choice.
        let end = ProcessInfo.processInfo.systemUptime + 0.8
        repeat {
            settle.wait(quiet: max(quiet, 0.06))
            guard active() else { return changed }
            if let final = control(), let value = final.valueText, matches(value), value != node.valueText,
               popup(final) == nil, HandsAX.attribute(node.element, kAXExpandedAttribute) as? Bool != true {
                return Outcome(effect: "confirmed", evidence: "value_changed")
            }
        } while axDone(pressed) && ProcessInfo.processInfo.systemUptime < end
        let uncertain = Outcome(status: "failed", stop: "target_changed", detail: "The option did not confirm. Check the current value before trying again.")
        return stillOpen() ? dismiss(uncertain) : uncertain
    }

    func select(_ option: String, in node: HandsNode, bound: Bound, settle: HandsSettle, quiet: TimeInterval,
                        checkApproval: () -> Outcome?) -> Outcome {
        let want = HandsAX.clean(option).lowercased()
        func matches(_ text: String) -> Bool { text.lowercased() == want }
        if node.axRole == "AXPopUpButton" || node.axRole == "AXComboBox" {
            guard let current = currentChoice(node, in: bound) else { return Outcome(status: "failed", stop: "target_changed") }
            if let value = current.valueText, matches(value) { return Outcome(effect: "confirmed") }
            if Self.inWebArea(node.element) {
                return selectWebOption(option, in: current, bound: bound, settle: settle, quiet: quiet, checkApproval: checkApproval)
            }
        }
        let pauses = gate.observe().pauses
        func verifyOption() -> Outcome {
            for _ in 0...3 {
                settle.wait(quiet: quiet, cap: 0.25)
                guard gate.isRunning, gate.observe().pauses == pauses,
                      let fresh = currentChoice(node, in: bound) else { return Outcome(effect: "sent") }
                if let value = fresh.valueText, matches(value) {
                    return Outcome(effect: "confirmed", evidence: "value_changed")
                }
            }
            return Outcome(effect: "noop", stop: "noop")
        }
        if node.axRole == "AXComboBox", settable(node.element, kAXValueAttribute) {
            if let failure = checkApproval() { return failure }
            guard owns(node.element, in: bound), gate.isRunning else { return focusFailure(bound) }
            AXUIElementSetAttributeValue(node.element, kAXValueAttribute as CFString, option as CFString)
            return verifyOption()
        }
        if node.axRole == "AXPopUpButton" {
            // AXShowMenu (or AXPress) opens the menu without moving the pointer. A timer in every run-loop
            // mode then finds and presses the item: it fires inside the menu's own tracking loop too, which is
            // where an open menu in Foveo's own process keeps this thread.
            let opener = !Self.webBrowsers.contains(bound.bundle) && actions(node.element).contains(kAXShowMenuAction as String)
                ? kAXShowMenuAction : kAXPressAction
            if let failure = checkApproval() { return failure }
            guard gate.isRunning, gate.observe().pauses == pauses else { return Outcome(status: "not_run", interrupted: true) }
            var pressed = false
            let finder = Timer(timeInterval: 0.03, repeats: true) { timer in
                var item: AXUIElement?
                HandsAX.walk(node.element, budget: 0.2) { child, _, _ in
                    if child.axRole == "AXMenuItem", matches(child.name) { item = child.element }
                    return item == nil
                }
                guard let item else { return }
                timer.invalidate()
                guard self.gate.isRunning, self.gate.observe().pauses == pauses else {
                    _ = AXUIElementPerformAction(item, kAXCancelAction as CFString)
                    return
                }
                pressed = true
                _ = AXUIElementPerformAction(item, kAXPressAction as CFString)
            }
            RunLoop.current.add(finder, forMode: .common)
            _ = AXUIElementPerformAction(node.element, opener as CFString)
            let end = Date().addingTimeInterval(1.5)
            while !pressed, gate.isRunning, gate.observe().pauses == pauses, Date() < end { CFRunLoopRunInMode(.defaultMode, 0.03, true) }
            finder.invalidate()
            // A closing menu stops the run loop it tracked in; take that stop here, so it never ends an
            // outer loop that is not expecting it.
            let drain = Date().addingTimeInterval(0.25)
            while Date() < drain { CFRunLoopRunInMode(.defaultMode, 0.02, true) }
            guard pressed else {
                if let menu = (HandsAX.attribute(node.element, kAXChildrenAttribute) as? [AXUIElement])?.first {
                    _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
                }
                return Outcome(status: "failed", stop: "not_found", detail: "No option named \"\(HandsAX.clean(option, 40))\".")
            }
            return verifyOption()
        }
        // A group of radio buttons, a list, table or outline: choose the matching child.
        var target: HandsNode?
        HandsAX.walk(node.element, budget: 0.3) { child, depth, _ in
            guard depth > 0 else { return true }
            if ["radio", "row", "cell", "menuitem", "tab"].contains(child.role), matches(child.name) || matches(child.valueText ?? "") { target = child }
            return target == nil
        }
        guard let target else { return Outcome(status: "failed", stop: "not_found", detail: "No option named \"\(HandsAX.clean(option, 40))\".") }
        if let failure = checkApproval() { return failure }
        guard owns(target.element, in: bound), gate.isRunning else { return focusFailure(bound) }
        if target.role == "row" || target.role == "cell", settable(target.element, kAXSelectedAttribute) {
            AXUIElementSetAttributeValue(target.element, kAXSelectedAttribute as CFString, kCFBooleanTrue)
        } else {
            _ = HandsAX.performActionResult(
                target.element,
                kAXPressAction as CFString,
                timeout: 1.5,
                abort: { [gate] in gate.isStopped }
            )
        }
        for _ in 0...3 {
            settle.wait(quiet: quiet, cap: 0.25)
            guard gate.isRunning, gate.observe().pauses == pauses, owns(target.element, in: bound),
                  let after = HandsAX.node(target.element), after.fingerprint == target.fingerprint else {
                return Outcome(effect: "sent")
            }
            if after.checked == true { return Outcome(effect: "confirmed", evidence: "checked_changed") }
            if HandsAX.attribute(target.element, kAXSelectedAttribute) as? Bool == true {
                return Outcome(effect: "confirmed", evidence: "selection_changed")
            }
        }
        // The app said something changed, but nothing Foveo reads shows the choice.
        return settle.changed ? Outcome(effect: "unverified") : Outcome(effect: "noop", stop: "noop")
    }
}
