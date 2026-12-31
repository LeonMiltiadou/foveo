import AppKit
import ApplicationServices

extension HandsMacExecutor {
    /// The bar is nonactivating. A person's Allow authorizes the action,
    /// never a switch away from a different foreground window.
    struct ApprovalFocus {
        let input: Int64
        let switched: Bool
        let pid: pid_t?
        let window: AXUIElement?
    }

    func askForApproval() -> ApprovalFocus? {
        guard gate.ask() else { return nil }
        let input = gate.inputStamp
        let switched = returnForReading(since: gate.observe().pauses, input: input)
        let pid = (liveInput || labWindowFocus) ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil
        let window = pid.flatMap { pid in Self.onOwner(pid) { HandsAX.focusedWindow(pid: pid) } }
        return ApprovalFocus(input: input, switched: switched, pid: pid, window: window)
    }

    func approvalFailure(_ question: ApprovalFocus, resume: Bool) -> String? {
        guard gate.inputStamp == question.input else { return "input_during_approval" }
        if let pid = question.pid {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return "approval_focus_changed" }
            if let window = question.window {
                let current = Self.onOwner(pid) { HandsAX.focusedWindow(pid: pid) }
                guard let current, CFEqual(current, window) else { return "approval_focus_changed" }
            }
        }
        if question.switched {
            let (origin, work) = stateLock.withLock { (sessionBackTo, sessionWork) }
            guard let origin, isFront(origin) else { return "approval_focus_changed" }
            if resume {
                guard let work, resumeWork(work, input: question.input) else {
                    return gate.inputStamp == question.input ? "approval_resume_failed" : "input_during_approval"
                }
            }
        }
        return gate.inputStamp == question.input ? nil : "input_during_approval"
    }

    /// Bind permission to the actual page, control and exposed form state.
    /// Only a process-local comparison survives the walk. Never return or log
    /// form contents, and never rely on a partial form to authorize dispatch.
    enum ApprovalPage: Equatable {
        case native, unreadable
        case page(HandsRefs.AXElementKey, HandsRefs.AXElementKey?, Int)

        var permitsRedraw: Bool {
            if case .page(_, nil, _) = self { return true }
            return false
        }

        static func read(_ target: AXUIElement, in window: AXUIElement, verb: String) -> Self {
            var next: AXUIElement? = target
            var form: AXUIElement?
            for _ in 0..<64 {
                guard let current = next, let role = HandsAX.string(current, kAXRoleAttribute) else { return .unreadable }
                if CFEqual(current, window) { return .native }
                if role == "AXWebArea" {
                    guard HandsAX.isInside(current, window) else { return .unreadable }
                    // Only a named button press can follow a remount. Keep the document,
                    // form, other controls and all pointer/keyboard targets bound to AX.
                    guard let button = HandsAX.node(target) else { return .unreadable }
                    let redraw = verb == "press" && button.axRole == "AXButton" && button.role == "button"
                        && !button.name.isEmpty && button.enabled && button.frame?.isEmpty == false
                    var state = Hasher()
                    state.combine(form.map { HandsRefs.AXElementKey(element: $0) })
                    // HTML can associate a button with a form outside its
                    // ancestor chain. In that case bind the exposed controls
                    // in the document, without depending on its changing title.
                    var unreadable = false, foundTarget = false
                    let partial = HandsAX.walk(form ?? current, budget: 0.8, maxNodes: 1200, strict: true, includeOffscreen: true) { item, depth, parents in
                        let isTarget = CFEqual(item.element, target)
                        if isTarget {
                            if foundTarget { unreadable = true }
                            foundTarget = true
                        }
                        let valued = ["textbox", "searchbox", "combobox", "slider", "spinbutton", "date"].contains(item.role)
                        let choice = ["checkbox", "switch", "radio"].contains(item.role)
                        if item.secure || (valued && item.valueText == nil) || (choice && item.checked == nil) {
                            unreadable = true
                            return false
                        }
                        let buttonPart = redraw && (isTarget || parents.contains { CFEqual($0.element, target) })
                        if form != nil || valued || choice || isTarget || buttonPart || (redraw && item.role == "button") {
                            state.combine(depth)
                            state.combine(isTarget)
                            state.combine(item.axRole)
                            state.combine(item.subrole)
                            state.combine(item.identifier)
                            if buttonPart {
                                // A new button can also have a new static label child.
                                // Reject moved buttons, nested controls or a different owner.
                                guard isTarget || !HandsAX.interactive.contains(item.role) else {
                                    unreadable = true
                                    return false
                                }
                                state.combine(item.said)
                                if isTarget {
                                    guard let rect = item.frame, !rect.isEmpty, item.enabled,
                                          let parent = parents.last else { unreadable = true; return false }
                                    state.combine(HandsRefs.AXElementKey(element: parent.element))
                                    state.combine(rect.minX)
                                    state.combine(rect.minY)
                                    state.combine(rect.width)
                                    state.combine(rect.height)
                                }
                            } else {
                                state.combine(HandsRefs.AXElementKey(element: item.element))
                            }
                            state.combine(item.enabled)
                            state.combine(item.name)
                            state.combine(item.valueText)
                            state.combine(item.selected)
                            state.combine(item.checked)
                        }
                        // Opening a native select publishes temporary menu
                        // children. Bind the button and its value here. The
                        // picker checks the open menu, its exact membership
                        // and the unique enabled option at dispatch.
                        return !(verb == "select" && isTarget && item.axRole == "AXPopUpButton")
                    }
                    guard !partial, !unreadable, foundTarget else { return .unreadable }
                    return .page(.init(element: current), redraw ? nil : .init(element: target), state.finalize())
                }
                if form == nil, role == "AXForm" || HandsAX.string(current, kAXSubroleAttribute) == "AXLandmarkForm"
                    || HandsAX.string(current, "AXARIARole") == "form" { form = current }
                next = HandsAX.parent(current)
            }
            return .unreadable
        }
    }

    /// Shared only by the synchronous checks for one press. A page may
    /// replace its button even between pointer movement and mouse down.
    final class ApprovedButton {
        let target: JSONObject
        var current: HandsNode

        init(target: JSONObject, current: HandsNode) {
            self.target = target
            self.current = current
        }
    }

    func matchesApproval(_ page: ApprovalPage, target: AXUIElement, button: ApprovedButton?,
                                 in bound: Bound, verb: String) -> Bool {
        guard page != .unreadable else { return false }
        let element = button?.current.element ?? target
        let live = ApprovalPage.read(element, in: bound.window, verb: verb)
        if live == page { return true }
        // Never retry a changed snapshot or a slow read of an existing
        // control. Only a destroyed or detached handle permits one new, complete read.
        guard live == .unreadable, let button, page.permitsRedraw, HandsAX.isDetachedOrGone(element),
              case .node(let fresh, _) = resolveNow(button.target, in: bound, includeOffscreen: true),
              !CFEqual(fresh.element, element), fresh.enabled, !fresh.secure,
              fresh.fingerprint == button.current.fingerprint, fresh.frame == button.current.frame,
              ApprovalPage.read(fresh.element, in: bound.window, verb: verb) == page else { return false }
        button.current = fresh
        return true
    }

    func nextDeadline() -> Date {
        defer { handoffDeadline = nil }
        let deadline = Date().addingTimeInterval(decisionTimeout)
        return min(handoffDeadline ?? deadline, deadline)
    }

    func requestDecision(planId: String, step: Int, verb: String, about: JSONObject = [:], deadline: Date) -> String {
        let id = scopedQuestions ? UUID().uuidString : nil
        mailbox.beginDecision(step, id: id)
        var request: JSONObject = ["kind": "decision.request", "plan_id": planId, "step": step, "do": verb, "tier": "submit"]
        if let id {
            request["question_id"] = id
            request["decision_deadline_ms"] = Int(deadline.timeIntervalSince1970 * 1000)
        }
        sink?.event(request.merging(about) { a, _ in a })
        let builtin = stateLock.withLock { runApproval } == "builtin"
        let limit = builtin ? min(deadline, Date().addingTimeInterval(15)) : deadline
        if let answer = mailbox.waitDecision(until: limit, gate: gate) { return answer }
        return builtin && Date() < deadline ? "ask_human" : "timeout"
    }

    func pillAnswerWithNote(planId: String, step: Int, deadline: Date) -> (answer: String, note: String?) {
        let answer = mailbox.waitAnswer(until: deadline, gate: gate)
        let note = mailbox.takeAnswerNote()
        if let note { stateLock.withLock { pendingUserNote = note } }
        gate.answered()
        if scopedQuestions {
            let outcome = gate.isStopped ? "cancelled" : answer == "deny" ? "skip" : answer
            var event: JSONObject = ["kind": "step.answered", "plan_id": planId, "step": step, "outcome": outcome]
            if let note { event["user_note"] = note }
            sink?.event(event)
        }
        return (answer == "deny" ? "skip" : answer, note)
    }

    func pillAnswer(planId: String, step: Int, deadline: Date) -> String {
        pillAnswerWithNote(planId: planId, step: step, deadline: deadline).answer
    }

    /// The action an approval covers: what was asked about, why, the control it resolved to and the window.
    static func approvalKey(what: String, why: String, fingerprint: String?, window: CGWindowID?) -> String {
        [what, why, fingerprint ?? "", window.map { "\($0)" } ?? ""].joined(separator: "\u{1F}")
    }

    /// The line the approval card adds when earlier steps of the plan could not be confirmed: "Heads-up: steps
    /// 2–6 couldn't be confirmed". Nil when every earlier step was.
    static func headsUp(_ steps: [Int]) -> String? {
        let sorted = Set(steps).sorted()
        guard !sorted.isEmpty else { return nil }
        var runs = [(first: Int, last: Int)]()
        for n in sorted {
            if let last = runs.last, last.last + 1 == n { runs[runs.count - 1].last = n } else { runs.append((n, n)) }
        }
        let parts = runs.map { $0.first == $0.last ? "\($0.first)" : "\($0.first)–\($0.last)" }
        let list = parts.count == 1 ? parts[0] : parts.dropLast().joined(separator: ", ") + " and " + parts.last!
        return "Heads-up: step\(sorted.count > 1 ? "s" : "") \(list) couldn't be confirmed"
    }

    /// Ask-first apps need the person's Allow in the pill, once per session. Nil when the plan may go on.
    /// `opened`: an app the plan brought in, which the hub never classified, so the policy's ask list counts
    /// too (for the app a plan starts in, the hub already asks at every step).
    enum AppAnswer { case allowed, granted(Int64), paused, refused(status: String, reason: String) }

    func needsAllow(_ app: String, bundle: String, opened: Bool, preview: Bool = false, trustMode: String? = nil) -> Bool {
        let askList = opened ? policy["ask_apps"] as? [String] ?? [] : []
        let (allowed, decided, external) = stateLock.withLock { (allowedApps.contains(bundle), decidedApps.contains(bundle), runApproval == "external") }
        let mode = effectiveTrustMode(trustMode)
        let isExternal = preview ? policy.string("approval") == "external" : external
        // In promptless built-in mode, built-in ask-first apps run without routine popups;
        // explicit user-configured ask_apps and external approval still apply.
        if HandsGuard.askFirst(bundle: bundle), isExternal || mode != "promptless" { return !allowed }
        guard HandsRules.appMatches(app, askList) || HandsRules.appMatches(bundle, askList) else { return false }
        // Under external approval only this plan's decision counts, never an Allow cached from another plan.
        if preview { return policy.string("approval") == "external" || !allowed }
        return external ? !decided : !(allowed || decided)
    }

    /// `.paused`: a Pause landed while asking. Nothing was decided; the caller asks again after Resume.
    func allowApp(_ app: String, bundle: String, planId: String, step: Int, verb: String, intent: String,
                          opened: Bool = true, unverified: [Int] = []) -> AppAnswer {
        guard needsAllow(app, bundle: bundle, opened: opened) else { return .allowed }
        let input = gate.inputStamp
        let deadline = nextDeadline()
        // Under external approval an app on the policy's ask list is the decider's call, by the app Foveo
        // resolved, whatever the plan called it (the built-in ask-first apps still ask the person).
        if stateLock.withLock({ runApproval }) == "external", !HandsGuard.askFirst(bundle: bundle) {
            let decision = requestDecision(planId: planId, step: step, verb: verb, deadline: deadline)
            if decision == "timeout" { return .refused(status: "denied", reason: "timeout") }
            if gate.isStopped { return .refused(status: "stopped", reason: "stopped") }
            if decision == "deny" { return .refused(status: "denied", reason: "denied") }
            if decision != "ask_human" {
                stateLock.withLock { _ = decidedApps.insert(bundle) }
                return .granted(input)
            }
        }
        // Listening for the answer before anyone hears the question, so none is ever lost.
        guard let focus = askForApproval() else { return .paused }
        let question = mailbox.beginAsk()
        let why = HandsGuard.askFirst(bundle: bundle)
            ? HandsGuard.askFirstWhy(app: app, bundle: bundle)
            : "\(app) is on the Hands ask-first list."
        let duration = stateLock.withLock({ runApproval }) == "external" && !HandsGuard.askFirst(bundle: bundle) ? "plan" : "session"
        var asking: JSONObject = ["kind": "step.asking", "plan_id": planId, "step": step, "do": verb,
                                  "what": HandsAX.cap("use \(app) for this \(duration)"), "why": HandsAX.cap(why)]
        if !unverified.isEmpty { asking["unverified_before"] = unverified }
        sink?.event(asking)
        report(.asking(HandsAsking(intent: intent, what: "use \(app) for this \(duration)", why: why, headsUp: Self.headsUp(unverified),
                                   deadline: deadline, questionID: question)))
        let answer = pillAnswer(planId: planId, step: step, deadline: deadline)
        if answer == "paused" { return .paused }
        switch answer {
        case "allow":
            if let reason = approvalFailure(focus, resume: verb != "open") {
                return .refused(status: "stopped", reason: reason)
            }
            stateLock.withLock {
                guard ends == planEnds else { return }
                // The person's Allow for a decider's ask_human lasts for this plan only, like the decider's own.
                if runApproval == "external", !HandsGuard.askFirst(bundle: bundle) { _ = decidedApps.insert(bundle) } else { _ = allowedApps.insert(bundle) }
            }
            return .granted(input)
        case "timeout": return .refused(status: "denied", reason: "timeout")
        case "stop": return .refused(status: "stopped_by_user", reason: "stopped_by_user")
        default: return .refused(status: "denied", reason: "app_declined")
        }
    }
}
