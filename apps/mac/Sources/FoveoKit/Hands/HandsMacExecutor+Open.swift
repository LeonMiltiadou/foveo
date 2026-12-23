import AppKit
import ApplicationServices

extension HandsMacExecutor {
    /// Confirms an app `open` when the target app cleanly launched or became frontmost
    /// without opening a document window yet (for example Preview with no open document).
    static func openWithoutWindowEvidence(isAppOpen: Bool, wasRunning: Bool, appRunning: Bool, isFrontmost: Bool) -> String? {
        guard isAppOpen, appRunning else { return nil }
        return (!wasRunning || isFrontmost) ? "focus_changed" : nil
    }

    /// http and https only, and never a browser's own pages. The hub checked this; the executor checks again.
    static func openable(_ raw: String) -> Bool {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host?.isEmpty == false else { return false }
        return !HandsRules.blockedUrlPrefixes.contains { raw.lowercased().hasPrefix($0) }
    }

    /// A wait with no window: time only, and the gate checked as it passes.
    func pause(ms: Int, expires: TimeInterval = .infinity) -> Outcome {
        let limit = min(Double(min(ms, 10_000)) / 1000, max(0, expires - ProcessInfo.processInfo.systemUptime))
        let end = ProcessInfo.processInfo.systemUptime + limit
        while ProcessInfo.processInfo.systemUptime < end {
            guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
            Thread.sleep(forTimeInterval: max(0, min(0.02, end - ProcessInfo.processInfo.systemUptime)))
        }
        return ProcessInfo.processInfo.systemUptime >= expires ? Outcome(status: "not_run", stop: "timeout") : Outcome()
    }

    /// Opens a URL in the default browser, or launches or switches to an app, then finds the window that came
    /// forward for the rest of the plan (none, if no window Foveo may use came).
    /// `window`: nil when nothing was dispatched (the plan keeps its window), .some(nil) when the open went
    /// out but no window Foveo may use came forward.
    func open(_ step: JSONObject, app: HandsApps.Found?, nextStepCreatesWindow: Bool = false, checkApproval: () -> Outcome?) -> (outcome: Outcome, window: Bound??) {
        guard gate.isRunning else { return (Outcome(status: "not_run", interrupted: true), nil) }
        // Running already: a window that does not come is asked for (Finder with none open). Never during a
        // cold launch, where an app may still be putting up its first window.
        let wasRunning = app.map(opener.running) ?? false
        // What was already there, so the window that comes is known as the session's own or the person's.
        let existing = Set(desktop.system.windows().map(\.id))
        let opened: Result<Set<pid_t>, Failure>
        // A URL lands in a browser that may already show a window: what it showed before is kept, so only a new
        // window, or one whose title changed, counts as what the open brought forward.
        var before: [CGWindowID: String?]?
        HandsSynthetic.lastActivation.value = HandsClockNs.now()
        if let app {
            if let failure = checkApproval() { return (failure, nil) }
            guard gate.isRunning else { return (Outcome(status: "not_run", interrupted: true), nil) }
            opened = opener.app(app)
        } else {
            let raw = step.string("url")
            guard Self.openable(raw), let url = URL(string: raw) else { return (Outcome(status: "not_run", stop: "blocked_url"), nil) }
            let running = opener.handler(url).map { NSRunningApplication.runningApplications(withBundleIdentifier: $0.bundle).map(\.processIdentifier) } ?? []
            before = titles(of: Set(running))
            if let failure = checkApproval() { return (failure, nil) }
            guard gate.isRunning else { return (Outcome(status: "not_run", interrupted: true), nil) }
            opened = opener.url(url)
        }
        let pids: Set<pid_t>
        switch opened {
        case .failure(let failure):
            let detail = failure.code == "step_failed" ? (app.map { "\($0.name) did not open." } ?? "No browser opened that address.") : nil
            return (Outcome(status: "failed", stop: failure.code, detail: detail), nil)
        case .success(let found): pids = found
        }
        let openFreshWindow: (HandsApps.Found, Set<pid_t>) throws -> (bound: Bound, confirmed: Bool)? = { app, basePids in
            guard self.gate.isRunning, !self.gate.recentInput else { return nil }
            var allPids = basePids
            var reopened = false
            if case .success(let more) = self.opener.reopen(app) {
                allPids = basePids.union(more)
                reopened = true
            }
            guard reopened || self.liveInput else { return nil }
            let immediate = try self.frontWindow(of: allPids, before: before, existing: existing, activateIfNeeded: true, timeout: 0.6)
            if let immediate { return immediate }
            var pressedMenu = false
            if self.liveInput, step["create_window"] as? Bool != false, self.gate.isRunning, !self.gate.recentInput,
               let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier, allPids.contains(frontPid),
               !self.isSecureInputActive {
                let fallbacks: [[String]] = [["File", "New Window"], ["File", "New"], ["File", "New Document"]]
                for path in fallbacks {
                    guard self.gate.isRunning, !self.gate.recentInput, !self.isSecureInputActive,
                          NSWorkspace.shared.frontmostApplication?.processIdentifier == frontPid,
                          self.allWindows().filter({ allPids.contains($0.pid) && $0.onScreen }).isEmpty else { break }
                    let pressAction: HandsAX.ActionResult? = Self.onOwner(frontPid) {
                        guard case .success(let item) = HandsApplicationMenu.item(pid: frontPid, step: ["path": path]) else { return nil }
                        guard self.gate.isRunning, !self.gate.recentInput, !self.isSecureInputActive,
                              NSWorkspace.shared.frontmostApplication?.processIdentifier == frontPid,
                              self.allWindows().filter({ allPids.contains($0.pid) && $0.onScreen }).isEmpty else { return nil }
                        return HandsAX.performActionResult(
                            item.element,
                            kAXPressAction as CFString,
                            timeout: 1.5,
                            abort: { self.gate.isStopped }
                        )
                    }
                    if let pressAction {
                        if pressAction.aborted { return nil }
                        if pressAction.mayHaveActed {
                            pressedMenu = true
                            break
                        }
                    }
                }
            }
            guard reopened || pressedMenu else { return nil }
            return try self.frontWindow(of: allPids, before: before, existing: existing, activateIfNeeded: true, timeout: 3.9)
        }
        var found: (bound: Bound, confirmed: Bool)?
        var failureDetail: String?
        do {
            let initialTimeout: TimeInterval = wasRunning ? 1.5 : 6
            found = try frontWindow(of: pids, before: before, existing: app != nil ? existing : nil, activateIfNeeded: app != nil, timeout: initialTimeout)
            if found == nil, wasRunning, let app, gate.isRunning, !gate.recentInput {
                // Prefer an existing document on a different desktop to creating
                // another one. Do not guess between multiple hidden documents.
                // Filter to real document windows so phantom/panel helpers never trip false `no_window`.
                let existingWindows = allWindows().filter { pids.contains($0.pid) }
                let existingDocs = HandsWindows.documents(existingWindows, kinds: HandsWindows.kinds(existingWindows))
                let wantsNewWindow = step["new_window"] as? Bool == true
                if existingDocs.count == 1, let only = existingDocs.first, !only.onScreen {
                    do {
                        let target = try bind("window:\(only.id)", bringForward: true, allowed: { [gate] in gate.isRunning && !gate.recentInput })
                        guard isFront(ReturnWindow(target)) else { throw Failure(code: "focus_elsewhere") }
                        found = (target, true)
                    } catch let err as Failure where err.code == "window_not_visible" || err.code == "focus_elsewhere" {
                        if wantsNewWindow {
                            found = try openFreshWindow(app, pids)
                        } else {
                            failureDetail = Self.offSpaceWindowDetail(app: app.name, windows: existingDocs)
                            throw Failure(code: "window_not_visible")
                        }
                    }
                } else if existingDocs.isEmpty {
                    // When the next step in the same plan explicitly creates a window (e.g. `key Meta+n`
                    // or `menu File > New Window`), let this `open` hand `boundApp` straight to that step
                    // instead of racing to open a duplicate window or failing with `no_window`.
                    if !nextStepCreatesWindow {
                        found = try openFreshWindow(app, pids)
                    }
                } else if !existingDocs.isEmpty {
                    let onlyOffSpace = !existingDocs.contains(where: \.onScreen)
                    if onlyOffSpace, wantsNewWindow {
                        found = try openFreshWindow(app, pids)
                    } else if onlyOffSpace {
                        failureDetail = Self.offSpaceWindowDetail(app: app.name, windows: existingDocs)
                        throw Failure(code: "window_not_visible")
                    } else if !nextStepCreatesWindow {
                        throw Failure(code: "no_window")
                    }
                }
            }
        } catch {
            return (Outcome(status: "failed", stop: (error as? Failure)?.code ?? "step_failed", detail: failureDetail), .some(nil))
        }
        if let window = found?.bound {
            stateLock.withLock {
                openedFresh[window.pid] = app != nil && !wasRunning
                openedBefore = existing
            }
        }
        if found == nil {
            if app != nil, liveInput {
                // Allow a brief activation settle for windowless apps (e.g. Chrome with 0 windows)
                // so `isFrontmost` is accurate before handing `boundApp` to the next step.
                let frontDeadline = Date().addingTimeInterval(0.5)
                while gate.isRunning, !gate.recentInput,
                      NSWorkspace.shared.frontmostApplication.map({ pids.contains($0.processIdentifier) }) != true,
                      Date() < frontDeadline {
                    Thread.sleep(forTimeInterval: 0.025)
                }
            }
            let appRunning = pids.contains { NSRunningApplication(processIdentifier: $0)?.isTerminated == false }
            let isFrontmost = NSWorkspace.shared.frontmostApplication.map { pids.contains($0.processIdentifier) } == true
            if let evidence = Self.openWithoutWindowEvidence(isAppOpen: app != nil, wasRunning: wasRunning,
                                                             appRunning: appRunning, isFrontmost: isFrontmost) {
                return (Outcome(effect: "confirmed", evidence: evidence), .some(nil))
            }
        }
        return (Outcome(effect: found?.confirmed == true ? "confirmed" : "unverified",
                        evidence: found?.confirmed == true ? "window_opened" : nil), .some(found?.bound))
    }

    /// Every window those processes have, wherever it is (another Space, minimized, hidden), so one that merely
    /// comes on screen is never taken for a new one. The title where Accessibility can read it (Quartz may
    /// withhold it), nil where it cannot: a change there can never be confirmed.
    func titles(of pids: Set<pid_t>) -> [CGWindowID: String?] {
        var out = [CGWindowID: String?]()
        for row in HandsWindows.rows(CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID)) {
            guard let id = row[kCGWindowNumber as String] as? Int, let pid = (row[kCGWindowOwnerPID as String] as? Int).map(pid_t.init),
                  pids.contains(pid) else { continue }
            let window = CGWindowID(id)
            out[window] = .some(Self.onOwner(pid) {
                HandsWindows.element(for: window, pid: pid).flatMap { HandsAX.string($0, kAXTitleAttribute) }
            })
        }
        return out
    }

    enum OpenCandidateKind: Equatable {
        case unavailable, modal, panel, document, documentWithSheet, tabs, page
    }

    /// Pure classification for `openCandidates(_:)`: a document window with an attached sheet
    /// is a valid `.documentWithSheet` candidate to activate and bind, never a blocking `.modal`.
    static func classifyOpenCandidate(
        isModalAttr: Bool,
        subrole: String,
        hasSheets: Bool,
        isBrowser: Bool,
        hasTabs: Bool,
        hasPage: Bool
    ) -> OpenCandidateKind {
        if isModalAttr || subrole == "AXSystemDialog" { return .modal }
        if HandsWindows.paletteSubroles.contains(subrole) || (isBrowser && subrole == "AXDialog") { return .panel }
        if hasSheets { return .documentWithSheet }
        guard isBrowser else { return .document }
        if hasTabs { return .tabs }
        if hasPage { return .page }
        // A brand-new browser standard window (e.g. Chrome after Meta+n while its renderer/AX tree
        // is still mounting) is a valid fallback document candidate, never a dropped transient panel.
        return subrole == "AXStandardWindow" ? .document : .panel
    }

    /// Orders candidate windows for `open`: tabbed browser windows first, then pages, then plain
    /// documents, then documents with an attached sheet. Never throws `dialog` on `open`.
    static func rankOpenCandidates(_ candidates: [(info: HandsWindows.Info, kind: OpenCandidateKind)]) -> [HandsWindows.Info] {
        var tabs = [HandsWindows.Info]()
        var pages = [HandsWindows.Info]()
        var plain = [HandsWindows.Info]()
        var withSheet = [HandsWindows.Info]()
        for entry in candidates {
            switch entry.kind {
            case .tabs: tabs.append(entry.info)
            case .page: pages.append(entry.info)
            case .document: plain.append(entry.info)
            case .documentWithSheet: withSheet.append(entry.info)
            case .modal, .panel, .unavailable: break
            }
        }
        return tabs + pages + plain + withSheet
    }

    /// Prefer a browser window with a real tab strip or page to a transient panel.
    /// Document windows with an attached sheet are valid candidates so `open` brings them forward
    /// and binds their sheet cleanly instead of throwing `dialog`.
    func openCandidates(_ pids: Set<pid_t>) throws -> [HandsWindows.Info] {
        let visible = HandsWindows.list().filter { $0.onScreen && pids.contains($0.pid) }
        var classified = [(info: HandsWindows.Info, kind: OpenCandidateKind)]()
        for info in visible {
            guard gate.isRunning, !gate.recentInput else { break }
            guard HandsGuard.stop(pid: info.pid, window: info.id, title: info.title, chromeHands: chromeHands) == nil else { continue }
            let browser = Self.webBrowsers.contains(HandsWindows.bundleID(info.pid))
            if browser { wake(info.pid) }
            let kind: OpenCandidateKind = Self.onOwner(info.pid) {
                guard let element = HandsWindows.element(for: info.id, pid: info.pid) else { return .unavailable }
                let subrole = HandsAX.string(element, kAXSubroleAttribute) ?? ""
                let isModal = HandsAX.attribute(element, kAXModalAttribute) as? Bool == true
                let hasSheets = !HandsWindows.sheetElements(of: element).isEmpty
                var tabs = false, page = false
                if browser, !isModal, subrole != "AXSystemDialog", !HandsWindows.paletteSubroles.contains(subrole),
                   subrole != "AXDialog", !hasSheets {
                    HandsAX.walk(element, budget: 0.12, maxNodes: 800) { node, _, _ in
                        if node.axRole == "AXWebArea" { page = true; return false }
                        if node.role == "tablist" || node.role == "tab" { tabs = true }
                        return !tabs
                    }
                }
                return Self.classifyOpenCandidate(
                    isModalAttr: isModal,
                    subrole: subrole,
                    hasSheets: hasSheets,
                    isBrowser: browser,
                    hasTabs: tabs,
                    hasPage: page
                )
            }
            if kind == .modal { throw Failure(code: "dialog") }
            classified.append((info, kind))
            if kind == .tabs { break }
        }
        return Self.rankOpenCandidates(classified)
    }
}
