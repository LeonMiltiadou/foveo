import AppKit
import ApplicationServices

extension HandsMacExecutor {
    struct Delivery {
        let route: String
        let receiver: String
        static let foreground = Delivery(route: "foreground_only", receiver: "")
    }

    // Issued only for an exact live object. A redraw, process restart or
    // window replacement needs another preview, even for an identical name.
    struct Receiver {
        let window: ReturnWindow
        let element: AXUIElement
        let application: NSRunningApplication
        let fingerprint: String
        let id = UUID().uuidString
    }

    static let backgroundPressRoles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton"]
    static let windowChromeSubroles: Set<String> = ["AXCloseButton", "AXZoomButton", "AXFullScreenButton", "AXMinimizeButton"]

    /// Pure eligibility predicate for background `ax_action` delivery on `press`/`toggle`.
    /// Permits native buttons, checkboxes, radios, and pop-up buttons while strictly excluding
    /// browsers, Chromium, Finder, web areas, secure fields, window chrome buttons, submit words,
    /// and modal-opening ellipsis controls.
    static func allowsBackgroundPressControl(
        axRole: String,
        subrole: String,
        name: String,
        said: String,
        bundle: String,
        isChromium: Bool,
        inWebArea: Bool,
        secure: Bool,
        hasPressAction: Bool
    ) -> Bool {
        guard hasPressAction, backgroundPressRoles.contains(axRole) else { return false }
        guard !webBrowsers.contains(bundle), !isChromium, bundle != "com.apple.finder",
              !inWebArea, !secure else { return false }
        guard !windowChromeSubroles.contains(subrole) else { return false }
        let label = (name + " " + said).trimmingCharacters(in: .whitespacesAndNewlines)
        if HandsRules.words(label).contains(where: HandsRules.submitWords.contains) { return false }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.hasSuffix("…") || trimmedName.hasSuffix("...") { return false }
        return true
    }

    /// Pure eligibility predicate for background `ax_action` delivery on native `menu` items.
    /// Excludes browsers, Chromium, Finder, risky/destructive menu paths, and modal-opening ellipsis items.
    static func allowsBackgroundMenu(
        path: [String],
        bundle: String,
        isChromium: Bool,
        hasPressAction: Bool
    ) -> Bool {
        guard hasPressAction, path.count >= 2 else { return false }
        guard !webBrowsers.contains(bundle), !isChromium, bundle != "com.apple.finder" else { return false }
        if HandsRules.isRiskyMenu(path) { return false }
        let leaf = path.last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if leaf.hasSuffix("…") || leaf.hasSuffix("...") { return false }
        return true
    }

    func delivery(_ step: JSONObject, node: HandsNode?, in bound: Bound) -> Delivery {
        Self.onOwner(bound.pid) {
            let verb = step.string("do")
            let route: String
            let element: AXUIElement
            var resolvedFingerprint = node?.fingerprint ?? ""
            guard let app = NSRunningApplication(processIdentifier: bound.pid), !app.isTerminated,
                  HandsAX.windowID(bound.window) == bound.id else { return .foreground }
            if verb == "wait" || verb == "assert" {
                route = "read"
                element = bound.window
            } else if verb == "menu" {
                guard bound.panel == nil, !isSecureInputActive,
                      menuWindow(bound),
                      let path = step["path"] as? [String],
                      case .success(let item) = HandsApplicationMenu.item(pid: bound.pid, step: step),
                      item.enabled,
                      Self.allowsBackgroundMenu(
                          path: path,
                          bundle: bound.bundle,
                          isChromium: isChromium(bound.pid),
                          hasPressAction: actions(item.element).contains(kAXPressAction as String)
                      ) else { return .foreground }
                route = "ax_action"
                element = item.element
                resolvedFingerprint = item.fingerprint
            } else {
                guard let node, bound.panel == nil, !isSecureInputActive,
                      !Self.webBrowsers.contains(bound.bundle), !isChromium(bound.pid),
                      bound.bundle != "com.apple.finder", !Self.inWebArea(node.element),
                      HandsWindows.sheetElements(of: bound.window).isEmpty,
                      let fresh = currentChoice(node, in: bound), fresh.enabled,
                      owns(fresh.element, in: bound), let frame = fresh.frame,
                      windowFrame(bound)?.intersects(frame) == true else { return .foreground }
                element = fresh.element
                switch verb {
                case "fill":
                    guard ["AXTextField", "AXTextArea"].contains(fresh.axRole),
                          fresh.role == "textbox", !keyboardWindow(bound),
                          settable(element, kAXValueAttribute), Self.readBack(element) != nil else { return .foreground }
                    route = "ax_value"
                case "toggle":
                    guard fresh.checked != nil,
                          Self.allowsBackgroundPressControl(
                              axRole: fresh.axRole, subrole: fresh.subrole, name: fresh.name, said: fresh.said,
                              bundle: bound.bundle, isChromium: isChromium(bound.pid),
                              inWebArea: Self.inWebArea(element), secure: fresh.secure,
                              hasPressAction: actions(element).contains(kAXPressAction as String)
                          ) else { return .foreground }
                    route = "ax_action"
                case "press":
                    guard Self.allowsBackgroundPressControl(
                        axRole: fresh.axRole, subrole: fresh.subrole, name: fresh.name, said: fresh.said,
                        bundle: bound.bundle, isChromium: isChromium(bound.pid),
                        inWebArea: Self.inWebArea(element), secure: fresh.secure,
                        hasPressAction: actions(element).contains(kAXPressAction as String)
                    ) else { return .foreground }
                    route = "ax_action"
                default: return .foreground
                }
            }
            let window = ReturnWindow(bound)
            let fingerprint = resolvedFingerprint
            return stateLock.withLock {
                if let known = receivers.first(where: { $0.window.same(as: window) && !$0.application.isTerminated && $0.application.isEqual(app) &&
                    $0.fingerprint == fingerprint && CFEqual($0.element, element) }) {
                    return Delivery(route: route, receiver: route + ":" + known.id)
                }
                let new = Receiver(window: window, element: element, application: app, fingerprint: fingerprint)
                if receivers.count >= 128 { receivers.removeFirst() }
                receivers.append(new)
                return Delivery(route: route, receiver: route + ":" + new.id)
            }
        }
    }

    // A strict write cannot enter any pointer, activation or keyboard fallback.
    func quietWrite(_ step: JSONObject, node: HandsNode?, in bound: Bound, receiver: String,
                    settle: HandsSettle, checkApproval: () -> Outcome?) -> Outcome {
        let refused = Outcome(status: "not_run", stop: "background_unavailable")
        let verb = step.string("do")
        guard ["fill", "press", "toggle", "menu"].contains(verb),
              gate.isRunning, !receiver.isEmpty,
              delivery(step, node: node, in: bound).receiver == receiver,
              keyboardMenu(bound) == nil else { return refused }
        if verb == "menu" {
            guard menuWindow(bound),
                  case .success(let current) = HandsApplicationMenu.item(pid: bound.pid, step: step),
                  current.enabled, actions(current.element).contains(kAXPressAction as String) else { return refused }
            if let failure = checkApproval() { return failure }
            guard menuWindow(bound) else { return refused }
            let menuBefore = HandsObserved.read(pid: bound.pid, window: bound.window)
            let controlsBefore = HandsObserved.WindowControls.read(window: bound.window)
            let markBeforeRead = HandsAX.readString(current.element, "AXMenuItemMarkChar")
            let markBefore: String? = markBeforeRead.ok ? (markBeforeRead.value ?? "") : nil
            let menuAction = HandsAX.performActionResult(
                current.element,
                kAXPressAction as CFString,
                timeout: 1.5,
                abort: { [gate] in gate.isStopped }
            )
            if menuAction.aborted { return Outcome(status: "unknown", interrupted: true) }
            settle.wait(quiet: Self.settleQuiet)
            guard menuAction.mayHaveActed else { return Outcome(status: "failed", stop: "step_failed") }
            if let ev = HandsObserved.menuEvidence(before: menuBefore, after: HandsObserved.read(pid: bound.pid, window: bound.window)) {
                return Outcome(effect: "confirmed", evidence: ev)
            }
            if let ev = HandsObserved.WindowControls.confirmedAppearance(
                before: controlsBefore, after: HandsObserved.WindowControls.read(window: bound.window)
            ) {
                return Outcome(effect: "confirmed", evidence: ev)
            }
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
            if let ev = HandsObserved.menuItemEvidence(markBefore: markBefore, markAfter: markAfter, itemStatus: status, parentValid: true) {
                return Outcome(effect: "confirmed", evidence: ev)
            }
            return Outcome(effect: "unverified")
        }
        guard let node, let fresh = currentChoice(node, in: bound) else { return refused }
        if verb == "fill" {
            let edit = fill(step.string("text"), into: fresh, bound: bound, settle: settle, quiet: Self.settleQuiet,
                        formatted: nil, backgroundOnly: true, checkApproval: checkApproval)
            return editorResult(edit, field: fresh, in: bound)
        }
        if verb == "toggle" || (fresh.axRole == "AXCheckBox" && fresh.checked != nil) {
            guard let before = fresh.checked else { return refused }
            let desired = step["on"] as? Bool ?? !before
            if before == desired { return Outcome(effect: "confirmed") }
            return changeChoice(fresh, to: desired, in: bound, settle: settle, quiet: Self.settleQuiet, checkApproval: checkApproval)
        }
        // Native AXButton / AXRadioButton / AXPopUpButton background AXPress (never activates or clicks).
        if let failure = checkApproval() { return failure }
        let controlBefore = HandsObserved.ControlState.read(fresh.element)
        let calcBefore = bound.bundle == "com.apple.calculator" ? HandsCalculator.displaySnapshot(in: bound.window) : nil
        let controlsBefore = HandsObserved.WindowControls.read(window: bound.window)
        let titleBefore = HandsAX.string(bound.window, kAXTitleAttribute) ?? ""
        let pressAction = HandsAX.performActionResult(
            fresh.element,
            kAXPressAction as CFString,
            timeout: 1.5,
            abort: { [gate] in gate.isStopped }
        )
        if pressAction.aborted { return Outcome(status: "unknown", interrupted: true) }
        let pressed = pressAction.mayHaveActed
        settle.wait(quiet: Self.settleQuiet)
        guard pressed || HandsAX.isGone(fresh.element) || settle.changed else {
            return Outcome(status: "failed", stop: "step_failed")
        }
        func readBackgroundButton() -> String? {
            if HandsAX.isGone(fresh.element) { return "element_gone" }
            if let direct = controlBefore?.change(on: fresh.element) { return direct }
            if let calcBefore, let calcAfter = HandsCalculator.displaySnapshot(in: bound.window), calcAfter != calcBefore {
                return "display_changed"
            }
            if let ev = HandsObserved.WindowControls.confirmedAppearance(
                before: controlsBefore, after: HandsObserved.WindowControls.read(window: bound.window)
            ) {
                return ev
            }
            let titleAfter = HandsAX.string(bound.window, kAXTitleAttribute) ?? ""
            if !titleAfter.isEmpty && titleAfter != titleBefore { return "title_changed" }
            return nil
        }
        let evidence = settle.reconcile(readBackgroundButton)
        return Outcome.read(evidence, otherwise: "unverified")
    }
}
