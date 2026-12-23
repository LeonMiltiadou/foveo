import AppKit
import ApplicationServices

extension HandsMacExecutor {
    // MARK: Returning focus

    /// Lightweight foreground witness for `background_only` plans. Never filtered by `HandsGuard.stop`
    /// because we only read its PID/windowID to verify background work did not disturb the person's
    /// frontmost app (e.g. Terminal, T3, Electron, or Foveo).
    struct ForegroundWitness: Equatable {
        let pid: pid_t
        let app: String
        let windowID: CGWindowID?
    }

    /// Per-plan focus origin captured before every non-`background_only` plan so Hands deterministically
    /// returns focus to whatever window the person was using (including Terminal, IDE, Electron, or Foveo).
    struct PlanOrigin {
        let pid: pid_t
        let app: String
        let bundle: String
        let windowID: CGWindowID?
        let element: AXUIElement?
    }

    /// Pure verification check for `ForegroundWitness` in `background_only` mode.
    static func witnessIntact(
        witness: ForegroundWitness,
        frontmostPID: pid_t?,
        boundPID: pid_t,
        allowSamePID: Bool
    ) -> Bool {
        guard frontmostPID == witness.pid else { return false }
        return allowSamePID || witness.pid != boundPID
    }

    /// Pure decision gate for per-plan focus restoration in `finishFocus`.
    static func shouldRestorePlanOrigin(
        stoleFocus: Bool,
        handback: Bool,
        isRunning: Bool,
        pausesUnchanged: Bool,
        inputUnchanged: Bool,
        recentInput: Bool,
        originPID: pid_t?,
        originBundle: String,
        boundPID: pid_t?,
        permitted: Bool = true,
        workStillFront: Bool = true,
        focusChangedStop: Bool = false
    ) -> Bool {
        guard stoleFocus, !handback, isRunning, pausesUnchanged, inputUnchanged, !recentInput,
              permitted, workStillFront, !focusChangedStop else {
            return false
        }
        guard let originPID, !HandsGuard.systemSecurity.contains(originBundle) else { return false }
        if let boundPID, originPID == boundPID { return false }
        return true
    }

    func captureForegroundWitness() -> ForegroundWitness? {
        guard liveInput || labWindowFocus, let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = app.processIdentifier
        let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        let topWindowID = rows.first {
            ($0[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid
                && ($0[kCGWindowLayer as String] as? Int ?? 0) == 0
        }.flatMap { ($0[kCGWindowNumber as String] as? Int).map(CGWindowID.init) }
        return ForegroundWitness(pid: pid, app: app.localizedName ?? "previous window", windowID: topWindowID)
    }

    func restoreForegroundWitness(_ witness: ForegroundWitness) {
        guard liveInput, !HandsGuard.secureInputOn,
              let app = NSRunningApplication(processIdentifier: witness.pid),
              !app.isTerminated, !app.isHidden,
              !HandsGuard.systemSecurity.contains(app.bundleIdentifier ?? "") else { return }
        app.activate(options: [])
    }

    /// Captures the currently frontmost app/window at the start of every non-`background_only` plan.
    /// Does NOT filter out Foveo, Terminal, or Electron windows; skips only system security prompts.
    func capturePlanOrigin(excluding boundPID: pid_t? = nil) -> PlanOrigin? {
        guard liveInput || labWindowFocus, let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = app.processIdentifier
        let bundle = app.bundleIdentifier ?? ""
        guard !HandsGuard.systemSecurity.contains(bundle) else { return nil }
        if let boundPID, pid == boundPID { return nil }
        guard liveInput || pid == getpid() else { return nil }
        let axWindow: (element: AXUIElement, id: CGWindowID)? = Self.onOwner(pid) {
            guard let element = HandsAX.focusedWindow(pid: pid),
                  let id = HandsAX.windowID(element) else { return nil }
            return (element, id)
        }
        let fallbackID: CGWindowID? = axWindow?.id ?? {
            let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
            return rows.first {
                ($0[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid
                    && ($0[kCGWindowLayer as String] as? Int ?? 0) == 0
            }.flatMap { ($0[kCGWindowNumber as String] as? Int).map(CGWindowID.init) }
        }()
        return PlanOrigin(
            pid: pid,
            app: app.localizedName ?? "previous window",
            bundle: bundle,
            windowID: fallbackID,
            element: axWindow?.element
        )
    }

    func planOriginIsFront(_ origin: PlanOrigin) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == origin.pid else { return false }
        guard let id = origin.windowID else { return true }
        return Self.onOwner(origin.pid) {
            if let focused = HandsAX.focusedWindow(pid: origin.pid).flatMap(HandsAX.windowID) {
                return focused == id
            }
            let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
            let topID = rows.first {
                ($0[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == origin.pid
                    && ($0[kCGWindowLayer as String] as? Int ?? 0) == 0
            }.flatMap { ($0[kCGWindowNumber as String] as? Int).map(CGWindowID.init) }
            return topID == id
        }
    }

    /// Deterministically restores focus to `origin` after a plan stole focus, without rejecting
    /// when the work window left an `AXSheet` open. Polls up to 400ms for frontmost confirmation.
    func restorePlanOrigin(_ origin: PlanOrigin, allowed: () -> Bool) -> Bool {
        guard allowed(), !isSecureInputActive, !HandsGuard.systemSecurity.contains(origin.bundle),
              let app = NSRunningApplication(processIdentifier: origin.pid),
              !app.isTerminated, !app.isHidden else { return false }
        if planOriginIsFront(origin) { return allowed() }
        app.activate(options: [])
        if let element = origin.element, let windowID = origin.windowID {
            Self.onOwner(origin.pid) {
                guard HandsAX.windowID(element) == windowID,
                      HandsAX.attribute(element, kAXMinimizedAttribute) as? Bool != true else { return }
                _ = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
            }
        }
        let deadline = Date().addingTimeInterval(0.4)
        while allowed() {
            if planOriginIsFront(origin) { return allowed() }
            if Date() >= deadline { break }
            Thread.sleep(forTimeInterval: 0.025)
        }
        return planOriginIsFront(origin) && allowed()
    }

    struct ReturnWindow {
        let id: CGWindowID
        let pid: pid_t
        let element: AXUIElement
        let app: String

        init(_ bound: Bound) {
            id = bound.id
            pid = bound.pid
            element = bound.window
            app = bound.app
        }

        func same(as other: ReturnWindow) -> Bool {
            pid == other.pid && id == other.id && CFEqual(element, other.element)
        }
    }

    func canFocus(_ pid: pid_t, _ id: CGWindowID) -> Bool {
        liveInput || (labWindowFocus && pid == getpid() && HandsGuard.isOwnAllowed(id))
    }

    /// Security classification includes every editable control. Only a subset
    /// actually needs a keyboard. Decide before the first action so a later
    /// key cannot pull focus back after a person has switched windows.
    func needsForeground(_ steps: [JSONObject], in bound: Bound) -> Bool {
        let browser = Self.webBrowsers.contains(bound.bundle) || isChromium(bound.pid)
        for step in steps.prefix(while: { $0.string("do") != "open" }) {
            switch step.string("do") {
            case "key", "type", "menu", "select_text": return true
            case "scroll" where browser && Self.pagesDocument(step): return true
            case "focus", "select":
                if browser { return true }
            case "fill":
                if browser || bound.bundle == "com.apple.finder" { return true }
                // A toolbar, web editor or non-settable field may need guarded
                // input. Resolve again at dispatch, never reuse this observation.
                guard let target = step["target"] as? JSONObject,
                      case .node(let field, _) = resolve(target, in: bound) else { continue }
                if Self.onOwner(bound.pid, {
                    Self.inWebArea(field.element) || !settable(field.element, kAXValueAttribute)
                }) { return true }
            default: break
            }
        }
        return false
    }

    /// Sample once before binding. Only this unchanged foreground window can
    /// be the source of a deliberate switch at the start of this plan.
    func captureOrigin() -> ReturnWindow? {
        guard liveInput || labWindowFocus, let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = app.processIdentifier
        guard liveInput || pid == getpid(), !HandsGuard.secureInputOn else { return nil }
        let origin: ReturnWindow? = Self.onOwner(pid) {
            guard let element = HandsAX.focusedWindow(pid: pid), let id = HandsAX.windowID(element),
                  canFocus(pid, id) else { return nil }
            let subrole = HandsAX.string(element, kAXSubroleAttribute) ?? ""
            guard subrole == "AXStandardWindow" || subrole.isEmpty,
                  HandsGuard.stop(pid: pid, window: id, title: HandsAX.string(element, kAXTitleAttribute) ?? "", chromeHands: false) == nil
            else { return nil }
            return ReturnWindow(Bound(id: id, pid: pid, window: element, app: app.localizedName ?? "previous window",
                                      bundle: app.bundleIdentifier ?? "", title: ""))
        }
        guard let origin, isFront(origin) else { return nil }
        stateLock.withLock {
            if ends == planEnds, !capturedOrigin {
                capturedOrigin = true
                sessionBackTo = origin
            }
        }
        return origin
    }

    /// Pure predicate for whether the bound window (including an attached `AXSheet` targeted by its own
    /// window ID) matches the app's currently focused window.
    static func sheetFocusMatches(boundIsSheet: Bool, focusedEqualsBound: Bool, focusedIDMatchesBound: Bool,
                                  boundIsSheetOfFocused: Bool) -> Bool {
        if focusedEqualsBound && focusedIDMatchesBound { return true }
        return boundIsSheet && boundIsSheetOfFocused
    }

    /// Pure focus co-ownership check for attached Save/Export sheets and post-Go-To-Folder
    /// AppKit/XPC panel transitions. Never permits a sibling standard document window or an
    /// unrelated application to co-own focus.
    static func panelTransitionFocusMatches(
        hasPanelContext: Bool,
        activeEqualsBoundOrSheet: Bool,
        activeIsSheetIDOfBound: Bool,
        activeIsPanelService: Bool,
        activeIsSamePID: Bool,
        activeSubrole: String,
        activeVisible: Bool,
        boundOrParentIsMain: Bool
    ) -> Bool {
        if activeEqualsBoundOrSheet || activeIsSheetIDOfBound { return true }
        guard hasPanelContext else { return false }
        if activeIsPanelService { return true }
        guard activeIsSamePID, activeSubrole != "AXStandardWindow" else { return false }
        if !activeVisible { return boundOrParentIsMain }
        return boundOrParentIsMain && !HandsWindows.documentSubroles.contains(activeSubrole)
    }

    /// Evaluates whether `active` (the app's currently focused AX window) is a valid focus co-owner
    /// for `bound` during attached sheet or Save/Export panel post-Go-To-Folder transitions.
    func panelFocusMatches(_ bound: Bound, active: AXUIElement, sheets: [AXUIElement] = [], hasPanelContext: Bool) -> Bool {
        let activeEqualsBoundOrSheet = CFEqual(active, bound.window)
            || sheets.contains(where: { CFEqual(active, $0) })
        let activeID = HandsAX.windowID(active)
        let sheetIDs = HandsWindows.sheetIDs(of: bound.window, pid: bound.pid)
        let activeIsSheetID = activeID.map { id in
            id == bound.id || sheetIDs.contains(id) || sheets.compactMap(HandsAX.windowID).contains(id)
        } ?? false
        if activeEqualsBoundOrSheet || activeIsSheetID { return true }
        guard hasPanelContext else { return false }
        let activePID = HandsAX.pid(active)
        let activeBundle = activePID.map(HandsWindows.bundleID) ?? ""
        let activeIsPanelService = HandsWindows.isPanelService(bundle: activeBundle)
        let activeIsSamePID = activePID == bound.pid
        let activeSubrole = HandsAX.string(active, kAXSubroleAttribute) ?? ""
        let activeVisible = activeID.map { windowIsVisible($0, pid: activePID ?? bound.pid) } ?? false
        let app = AXUIElementCreateApplication(bound.pid)
        HandsAX.setTimeout(app)
        let mainWindow = HandsAX.related(app, kAXMainWindowAttribute)
        let boundIsMain = mainWindow.map { main in
            CFEqual(main, bound.window)
                || HandsAX.windowID(main) == bound.id
                || HandsWindows.sheetElements(of: main).contains(where: { CFEqual($0, bound.window) })
        } ?? false
        return Self.panelTransitionFocusMatches(
            hasPanelContext: hasPanelContext,
            activeEqualsBoundOrSheet: activeEqualsBoundOrSheet,
            activeIsSheetIDOfBound: activeIsSheetID,
            activeIsPanelService: activeIsPanelService,
            activeIsSamePID: activeIsSamePID,
            activeSubrole: activeSubrole,
            activeVisible: activeVisible,
            boundOrParentIsMain: boundIsMain
        )
    }

    func isFront(_ target: ReturnWindow) -> Bool {
        guard canFocus(target.pid, target.id),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid,
              windowIsVisible(target.id, pid: target.pid) || HandsWindows.presence(target.id, pid: target.pid) == true else { return false }
        return Self.onOwner(target.pid) {
            guard let current = HandsAX.focusedWindow(pid: target.pid) else { return false }
            let boundIsSheet = HandsAX.string(target.element, kAXRoleAttribute) == "AXSheet"
            let boundIsSheetOfFocused = boundIsSheet
                && HandsWindows.sheetElements(of: current).contains { CFEqual($0, target.element) }
            return Self.sheetFocusMatches(
                boundIsSheet: boundIsSheet,
                focusedEqualsBound: CFEqual(current, target.element),
                focusedIDMatchesBound: HandsAX.windowID(current) == target.id,
                boundIsSheetOfFocused: boundIsSheetOfFocused
            )
        }
    }

    func recordWork(_ bound: Bound) {
        let work = ReturnWindow(bound)
        let origin = stateLock.withLock { () -> ReturnWindow? in
            guard ends == planEnds else { return nil }
            sessionWork = work
            return sessionBackTo
        }
        if let origin { report(.backTo(work.same(as: origin) ? nil : origin.app)) }
    }

    /// No title lookup, relaunch, unhide or deminiaturization. Verify both
    /// endpoints and leave a different foreground window alone.
    func transfer(from source: ReturnWindow, to target: ReturnWindow, allowed: () -> Bool) -> Bool {
        guard !source.same(as: target), allowed(), !HandsGuard.secureInputOn, isFront(source),
              canFocus(target.pid, target.id),
              let app = NSRunningApplication(processIdentifier: target.pid), !app.isHidden,
              HandsWindows.presence(target.id, pid: target.pid) == true,
              Self.onOwner(target.pid, {
                  guard HandsAX.windowID(target.element) == target.id,
                        HandsAX.attribute(target.element, kAXMinimizedAttribute) as? Bool != true,
                        HandsWindows.sheetElements(of: target.element).isEmpty,
                        HandsGuard.stop(pid: target.pid, window: target.id,
                                        title: HandsAX.string(target.element, kAXTitleAttribute) ?? "", chromeHands: false) == nil
                  else { return false }
                  if let current = HandsWindows.element(for: target.id, pid: target.pid) {
                      return CFEqual(current, target.element)
                  }
                  return !HandsAX.isGone(target.element)
              }), isFront(source), allowed() else { return false }
        // A Space switch can finish later than the app activation. Visibility
        // alone cannot distinguish two documents of the same app.
        guard bringForward(pid: target.pid, window: target.id, element: target.element, restoreMinimized: false, allowed: allowed)
        else { return false }
        // WindowServer can list a visible browser before AX reports it as
        // focused. Only wait for the requested window, never activate twice.
        let deadline = Date().addingTimeInterval(1.2)
        while allowed() {
            if isFront(target) { return allowed() }
            if Date() >= deadline { break }
            Thread.sleep(forTimeInterval: 0.025)
        }
        return false
    }

    func returnForReading(since pauses: Int64, input: Int64) -> Bool {
        let (origin, work) = stateLock.withLock { (sessionBackTo, sessionWork) }
        guard let origin, let work else { return false }
        return transfer(from: work, to: origin) {
            let now = self.gate.observe()
            return (now.state == .running || now.state == .asking) && now.pauses == pauses && self.gate.inputStamp == input &&
                !self.gate.recentInput && self.stateLock.withLock { self.planEnds == self.ends && self.mayReturn }
        }
    }

    /// Only an intentional transition from the starting window can reacquire
    /// the work window. A human switch or takeover instead stops the step.
    func resumeWork(_ work: ReturnWindow, input: Int64) -> Bool {
        guard let origin = stateLock.withLock({ sessionBackTo }) else { return false }
        let pauses = gate.observe().pauses
        return transfer(from: origin, to: work) {
            self.gate.isRunning && self.gate.observe().pauses == pauses && self.gate.inputStamp == input &&
                !self.gate.recentInput && self.stateLock.withLock { self.planEnds == self.ends && self.mayReturn }
        }
    }

    func frontmostMatches(_ bound: Bound) -> Bool {
        guard liveInput else { return true }
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier == bound.pid { return true }
        if HandsWindows.isPanelService(bundle: bound.bundle),
           HandsGuard.stop(app: front?.bundleIdentifier ?? "") == nil {
            return true
        }
        return false
    }

    func keyboardWindow(_ bound: Bound, requirePanelFieldFocus: Bool = true) -> Bool {
        if let panel = bound.panel {
            return frontmostMatches(bound) && panel.current(bound, requireFieldFocus: requirePanelFieldFocus, executor: self)
        }
        if let attached = bound.attachedSheet {
            return frontmostMatches(bound) && attached.current(bound, executor: self)
        }
        guard frontmostMatches(bound),
              HandsWindows.sheetElements(of: bound.window).isEmpty else { return false }
        if hasFinderEditor(bound) { return true }
        guard let focused = HandsAX.focusedWindow(pid: bound.pid) else { return false }
        let boundIsSheet = HandsAX.string(bound.window, kAXRoleAttribute) == "AXSheet"
        let boundIsSheetOfFocused = boundIsSheet
            && HandsWindows.sheetElements(of: focused).contains { CFEqual($0, bound.window) }
        if Self.sheetFocusMatches(
            boundIsSheet: boundIsSheet,
            focusedEqualsBound: CFEqual(focused, bound.window),
            focusedIDMatchesBound: HandsAX.windowID(focused) == bound.id,
            boundIsSheetOfFocused: boundIsSheetOfFocused
        ) {
            return true
        }
        if HandsWindows.matchesOwnedWindow(focused, in: bound, allowUnobservedSheets: false) {
            return true
        }
        let panelContext = boundIsSheet || hasPanelServiceCompanion(bound) || isStandaloneFilePanel(bound)
        return panelContext && panelFocusMatches(bound, active: focused, hasPanelContext: true)
    }

    func keyboardFocus(_ bound: Bound, matching intended: AXUIElement? = nil, afterReturn: AXUIElement? = nil) -> AXUIElement? {
        guard let owner = HandsAX.focusedElement(pid: bound.pid), owns(owner, in: bound),
              keyboardWindow(bound) else { return nil }
        let focused = Self.inlineEditor(owner) ?? owner
        guard CFEqual(owner, focused) || owns(focused, in: bound) else { return nil }
        if let intended, !CFEqual(focused, intended) {
            // Return can open the editor after the step settles. Only accept a new
            // focused field within the original list's one selected row.
            if let row = afterReturn, owns(intended, in: bound),
               (Self.finderSelectedItem(from: intended, in: bound)?.item ?? Self.selectedRow(intended)).map({ Self.finderSameItem($0, row) }) == true,
               HandsAX.isInside(focused, row), let field = HandsAX.node(focused),
               field.role == "textbox", field.focused, !field.secure, Self.selectedRange(focused) != nil { return focused }
            guard owns(intended, in: bound), let role = HandsAX.node(intended)?.role,
                  ["textbox", "searchbox", "combobox"].contains(role),
                  HandsAX.isInside(focused, intended, limit: 6) else { return nil }
        }
        return focused
    }

    func focusFailure(_ bound: Bound, _ issue: String = "The intended field does not have keyboard focus.") -> Outcome {
        let front = NSWorkspace.shared.frontmostApplication
        let actual = (liveInput ? front?.processIdentifier : bound.pid).flatMap { HandsAX.focusedWindow(pid: $0) }.flatMap(HandsAX.windowID)
        let name = HandsAX.clean(front?.localizedName ?? "unknown app", 60)
        let window = actual.map { "window:\($0)" } ?? "unknown"
        let same = actual == bound.id && (!liveInput || front?.processIdentifier == bound.pid)
        let location = same ? "The same window is in front, but its keyboard control changed or is unavailable."
            : "Target window:\(bound.id), keyboard window: \(window). In front: \(name)."
        return Outcome(status: "failed", stop: "focus_elsewhere", detail: "\(location) \(issue)")
    }

    // All reads (including proof) finish in the work window. Verify the
    // actual foreground window before sending the result to either hub.
    func finishFocus(
        _ reply: JSONObject,
        handback: Bool,
        initialPauses: Int64,
        initialInput: Int64,
        planOrigin: PlanOrigin? = nil,
        stoleFocus: Bool = false,
        workAppPID: pid_t? = nil
    ) -> JSONObject {
        var out = reply
        let safe = !handback && gate.isRunning && gate.observe().pauses == initialPauses &&
            gate.inputStamp == initialInput && !gate.recentInput
        let (origin, work, permitted) = stateLock.withLock { () -> (ReturnWindow?, ReturnWindow?, Bool) in
            guard ends == planEnds else { return (nil, nil, false) }
            mayReturn = mayReturn && safe
            return (sessionBackTo, sessionWork, mayReturn)
        }
        let allowPlanRestore: () -> Bool = { [self] in
            self.gate.isRunning && self.gate.observe().pauses == initialPauses &&
                self.gate.inputStamp == initialInput && !self.gate.recentInput &&
                self.stateLock.withLock { self.planEnds == self.ends && self.mayReturn }
        }
        // Prefer per-plan focus restoration whenever this plan captured a user window (including
        // Terminal, IDE, Electron, or Foveo) and stole focus away from it, while never chasing
        // a person who switched to another window during approval or execution.
        if let planOrigin {
            let focusChangedStop = [
                "approval_focus_changed", "focus_elsewhere", "foreground_changed", "input_during_approval",
            ].contains(out.string("reason"))
            let workIsFront: Bool = {
                if let work {
                    if isFront(work) { return true }
                    if work.pid != planOrigin.pid,
                       NSWorkspace.shared.frontmostApplication?.processIdentifier == work.pid {
                        // Allow restoration when the work window holds an attached sheet/popover or was
                        // just closed, but never override if focus moved to a sibling AXStandardWindow.
                        return Self.onOwner(work.pid) {
                            guard let focused = HandsAX.focusedWindow(pid: work.pid) else { return true }
                            if CFEqual(focused, work.element) || HandsAX.windowID(focused) == work.id { return true }
                            let subrole = HandsAX.string(focused, kAXSubroleAttribute) ?? ""
                            return subrole != "AXStandardWindow"
                        }
                    }
                    return false
                }
                if let workAppPID, workAppPID != planOrigin.pid {
                    return NSWorkspace.shared.frontmostApplication?.processIdentifier == workAppPID
                }
                return false
            }()
            let needsRestore = Self.shouldRestorePlanOrigin(
                stoleFocus: stoleFocus,
                handback: handback,
                isRunning: gate.isRunning,
                pausesUnchanged: gate.observe().pauses == initialPauses,
                inputUnchanged: gate.inputStamp == initialInput,
                recentInput: gate.recentInput,
                originPID: planOrigin.pid,
                originBundle: planOrigin.bundle,
                boundPID: nil,
                permitted: permitted,
                workStillFront: workIsFront,
                focusChangedStop: focusChangedStop
            )
            if needsRestore, !planOriginIsFront(planOrigin) {
                _ = restorePlanOrigin(planOrigin, allowed: allowPlanRestore)
            }
            stateLock.withLock { if ends == planEnds { mayReturn = false } }
            if planOriginIsFront(planOrigin) {
                out["returned"] = true
                out["return_reason"] = nil
                return out
            }
            if handback {
                out["return_reason"] = "The work window was left for the person to take over."
            } else if !safe || gate.observe().pauses != initialPauses || gate.recentInput || gate.inputStamp != initialInput {
                out["return_reason"] = "Focus was left alone after a pause, stop or change of activity."
            } else if focusChangedStop || (work != nil && !workIsFront) {
                out["return_reason"] = "The work window lost focus. Foveo left the new window alone."
            } else if !permitted {
                out["return_reason"] = "Foveo could not safely monitor changes of focus."
            } else {
                out["return_reason"] = "The starting window could not be restored safely."
            }
            return out
        }
        guard let origin else {
            out["return_reason"] = "No safe starting window was available for this session."
            return out
        }
        // Never chase a person who has moved on, including at session end.
        if permitted, !isFront(origin) { _ = returnForReading(since: initialPauses, input: initialInput) }
        stateLock.withLock { if ends == planEnds { mayReturn = false } }
        if isFront(origin) {
            out["returned"] = true
            out["return_reason"] = nil
        } else if handback {
            out["return_reason"] = "The work window was left for the person to take over."
        } else if !safe || gate.observe().pauses != initialPauses || gate.recentInput || gate.inputStamp != initialInput {
            out["return_reason"] = "Focus was left alone after a pause, stop or change of activity."
        } else if !permitted {
            out["return_reason"] = "Foveo could not safely monitor changes of focus."
        } else if let work, !isFront(work) {
            out["return_reason"] = "The work window lost focus. Foveo left the new window alone."
        } else {
            out["return_reason"] = "The exact starting window could not be restored safely."
        }
        return out
    }
}
