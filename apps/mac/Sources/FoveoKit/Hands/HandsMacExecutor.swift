import AppKit
import ApplicationServices
import Carbon

/// One hop onto the main run loop: the work, then its result.
final class HandsHop<T> {
    var work: (() -> T)?
    var result: T?
}

/// Where the executor's answers go: the in-process hub, or a hub over the HTTP long-poll channel.
protocol HandsExecutorSink: AnyObject, Sendable {
    func result(_ body: JSONObject)
    /// True once the hub accepted it.
    @discardableResult func event(_ body: JSONObject) -> Bool
}

/// The Mac executor: looks and plans against native windows through Accessibility. Prefers AXPress,
/// AXSetValue and AXShowMenu (background-safe, never moves the pointer), confirms by reading back,
/// settles on AXObserver notifications, and falls back to tagged synthetic events only when a control
/// ignores Accessibility. There is no clipboard path at all.
final class HandsMacExecutor: HandsLocalExecutor, @unchecked Sendable {
    let label = "Foveo for Mac"
    weak var sink: HandsExecutorSink?
    let gate = HandsGate()
    let takeover: HandsTakeover
    let synthetic = HandsSynthetic()
    private let refs = HandsRefs()
    private let refsLock = NSLock()
    private let lookQueue = DispatchQueue(label: "foveo.hands.mac.look", qos: .userInitiated)
    private let runQueue = DispatchQueue(label: "foveo.hands.mac.run", qos: .userInitiated)
    private let mailbox = Mailbox()
    /// False in tests and in Foveo Dev: no takeover tap and no synthetic events, Accessibility only.
    let liveInput: Bool
    /// Context and pop-up menus opening in the bound app, so one Foveo opened is always found.
    let menuWatch = HandsMenuWatch()
    /// Tests can intercept tagged events. Only the isolated CI browser fixture
    /// forwards pointer events, after checking the exact window and page.
    var inputOverride: ((CGEvent, pid_t?) -> Void)?

    /// Real input may go out: live input with Accessibility granted, or the lab's stand-in.
    private var canPost: Bool { inputOverride != nil || (liveInput && AXIsProcessTrusted()) }

    /// Posts one tagged event, to a process when given.
    private func post(_ event: CGEvent, pid: pid_t? = nil) {
        if let inputOverride {
            synthetic.stamp(event)
            inputOverride(event, pid)
        } else {
            synthetic.post(event, pid: pid)
        }
    }
    /// The pace the person chose in Settings. Calm there means every plan runs calm; Fast there is what a plan
    /// that names no pace gets.
    var personPace: () -> String = { "calm" }

    static func pace(person: String, plan: String?) -> String {
        guard person == "fast" else { return "calm" }
        return plan == "calm" ? "calm" : "fast"
    }

    /// Before each step: long enough on calm to see the brackets land; on fast, only a beat for the pill.
    static func dwell(pace: String) -> TimeInterval { pace == "fast" ? 0.02 : 0.32 }
    /// How long an app must stay quiet after a step before it counts as settled.
    static func settleQuiet(pace: String) -> TimeInterval { pace == "fast" ? 0.05 : 0.12 }
    /// The session bar. Main thread only: facts go to it through `report`.
    @MainActor weak var session: HandsSession?
    /// Tidy desktop: the windows this session opened.
    let desktop: HandsDesktop
    /// The person's "Pause new plans" in the bar: the next plan starts paused.
    let holdNext = HandsAtomic(0)
    private var handingBack = false
    private var sessionWork: ReturnWindow?
    /// Sessions ended so far, and that count when the running plan began (both under `stateLock`, with
    /// `current`, so an End and a plan starting are always one before the other): see `report`.
    private var ends = 0
    private var planEnds = 0
    private let sessionQueue = DispatchQueue(label: "foveo.hands.mac.session", qos: .userInitiated)
    /// Taken before the first bind, even if that bind switches Spaces. Never
    /// substitute another window of the same app, or a matching title.
    private var sessionBackTo: ReturnWindow?
    private var capturedOrigin = false
    private var mayReturn = false
    /// The lab can exercise focus between its own allowlisted windows only.
    var labWindowFocus = false
    /// What the bar last said, for the hub's session commands.
    private var sessionMirror: JSONObject = ["state": "off"]
    /// The app whose window stayed on another desktop, for the bar's "Switch to it".
    private var otherSpacePid: pid_t?
    /// The last open: whether its app was launched by it, and the windows there before it.
    private var openedFresh = [pid_t: Bool]()
    private var openedBefore = Set<CGWindowID>()
    /// Whether this executor tucks windows away: on the person's real desktop only with live input, and always
    /// with a stand-in desktop (tests) or in the lab host.
    var tidies: Bool
    /// Ask-first apps the person allowed in the pill this session, by bundle id.
    private var allowedApps = Set<String>()
    /// Apps a decider allowed for the plan running now (a decider answers for one plan, never the session).
    private var decidedApps = Set<String>()
    private var runApproval = ""
    // Confined to the serial run queue. Only the first handoff inherits an existing deadline.
    private var decisionTimeout: TimeInterval = 120
    private var handoffDeadline: Date?
    private var scopedQuestions = false
    /// Chromium browsers and Electron apps Foveo switched AXManualAccessibility on in this session, and when. Each
    /// is switched off again when the session ends. An app Foveo found already on is never listed: something else
    /// (VoiceOver, another tool) turned it on, and it stays as it was.
    private var chromiumWoken = [pid_t: Date]()
    /// Apps looked at this session: whether each is a Chromium shell, so each is checked once.
    private var chromiumChecked = [pid_t: Bool]()
    private struct Picture {
        let id = UUID().uuidString
        let map: HandsShot.ImageMap
    }

    /// Refs share a counter, but each preview is about one window. Looking at a
    /// different document must not change this one's hash or replace its map.
    private struct Observation {
        let pid: pid_t
        let window: AXUIElement
        let size: CGSize?
        let generation: Int
        var picture: Picture?
        var panel: SavePanel?

        func matching(_ bound: Bound) -> Observation? {
            pid == bound.pid && CFEqual(window, bound.window) ? self : nil
        }
    }
    private var observations = [CGWindowID: Observation]()
    private var pointerFrame: CGRect?
    private var pointerSignature: [String]?

    /// Absolute and normalized points both depend on layout. A drag between two freshly resolved
    /// controls can still proceed after a resize. A mixed drag cannot.
    static func usesCoordinates(_ step: JSONObject) -> Bool {
        switch step.string("do") {
        case "click_at", "stroke": return true
        case "drag": return HandsPointer.coordinates(step["from"]) != nil || HandsPointer.coordinates(step["to"]) != nil
        default: return false
        }
    }
    /// The image map a pointer step was read with: the same one classifies, rechecks and dispatches it, so a
    /// look taken meanwhile never moves where a pixel lands.
    /// nil between steps; .some(nil) for a pointer step that started with no picture, which stays without one.
    private var stepImageMap: HandsShot.ImageMap??
    /// A selection the plan made itself, current as the step starts: a key that types over it may shorten the text.
    private var stepSelection: SelectionMark?
    /// Waking a Chromium app and putting it back to sleep at session end never interleave.
    private let chromiumLock = NSLock()
    private var current: String?
    private var earlyStop = [String: String]()
    private let stateLock = NSLock()
    private var finderEditor: FinderEditor?
    private var chromeHandsCheck: (@Sendable () -> Bool)?
    private var policyStore: HandsPolicyStore?

    /// Whether Foveo for Chrome is connected as a browser executor: only then are Chromium windows its alone.
    func setChromeHands(_ check: (@Sendable () -> Bool)?) { stateLock.withLock { chromeHandsCheck = check } }
    var chromeHands: Bool { (stateLock.withLock { chromeHandsCheck })?() ?? false }

    /// The policy, for the deny and ask lists when a plan opens an app the hub never saw.
    func setPolicy(_ store: HandsPolicyStore?) {
        stateLock.withLock { policyStore = store }
        // What paused a plan goes to the same local audit log, so a pause nobody meant can be looked into.
        gate.setDebugLog(store.map { store in { @Sendable line in store.log(line) } })
    }
    private var policy: JSONObject { stateLock.withLock { policyStore }?.policy ?? [:] }

    /// Finds and opens apps and URLs. The real one refuses while there is no live input.
    var opener: HandsOpener

    init(liveInput: Bool, desktop: HandsDesktopSystem = HandsDesktopMac()) {
        self.liveInput = liveInput
        tidies = liveInput || !(desktop is HandsDesktopMac)
        takeover = HandsTakeover(gate: gate)
        opener = .workspace(live: liveInput)
        self.desktop = HandsDesktop(system: desktop)
        if liveInput && desktop is HandsDesktopMac { self.desktop.spaces = HandsSpaces.running }
        self.desktop.allowed = { [weak self] in self?.gate.isRunning == true }
        self.desktop.settings = { [weak self] in HandsDesktopSettings(policy: self?.policy ?? [:]) }
        self.desktop.onTuckedChange = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.session?.report(.tucked(self.desktop.tuckedCount))
            }
        }
        self.desktop.onParked = { [weak self] window, how in
            self?.sink?.event(["kind": "desktop.parked", "window": Int(window), "how": how])
        }
        // A click of the person's own in a window of the session's makes it theirs.
        gate.setHumanClick { [weak self] point in self?.desktop.adopt(at: point) }
    }

    // MARK: Mailbox: decisions from the hub and answers from the pill

    final class Mailbox: @unchecked Sendable {
        private let condition = NSCondition()
        private var pending: (step: Int, id: String?)?
        private var decision: String?
        private var answer: String?
        private var asking = false
        private var question = UUID()

        func beginDecision(_ step: Int, id: String?) {
            condition.withLock { pending = (step, id); decision = nil }
        }

        func decide(_ step: Int, id: String?, _ value: String) {
            condition.withLock {
                guard let pending, pending.step == step, pending.id == id, decision == nil else { return }
                decision = value
                condition.broadcast()
            }
        }

        func waitDecision(until deadline: Date, gate: HandsGate) -> String? {
            condition.withLock {
                defer { pending = nil; decision = nil }
                while decision == nil, !gate.isStopped, Date() < deadline {
                    condition.wait(until: min(deadline, Date().addingTimeInterval(0.05)))
                }
                return Date() < deadline ? decision : nil
            }
        }

        @discardableResult func beginAsk() -> UUID {
            condition.withLock {
                answer = nil
                asking = true
                question = UUID()
                return question
            }
        }

        /// Resume after a Pause that landed during a question: a wait that slept through both still hears
        /// that the question was interrupted, and asks again.
        func pauseEnded() {
            condition.withLock {
                guard asking, answer == nil else { return }
                answer = "paused"
                condition.broadcast()
            }
        }

        func answer(_ value: String, question id: UUID? = nil) {
            condition.withLock {
                guard asking, answer == nil, id == nil || id == question else { return }
                answer = value
                asking = false
                condition.broadcast()
            }
        }

        func waitAnswer(until deadline: Date, gate: HandsGate) -> String {
            condition.withLock {
                while answer == nil, Date() < deadline {
                    if gate.isStopped { asking = false; return "stop" }
                    // Never "skip": a Pause decides nothing, however soon Resume follows.
                    if gate.isPaused { asking = false; return "paused" }
                    condition.wait(until: min(deadline, Date().addingTimeInterval(0.05)))
                }
                asking = false
                if gate.isStopped { return "stop" }
                if Date() >= deadline { return "timeout" }
                return answer ?? "timeout"
            }
        }

        func reset() { condition.withLock { pending = nil; decision = nil; answer = nil; asking = false } }
    }

    // MARK: Pill buttons (main thread)

    /// The run loop notices the pause and reports it, whoever caused it.
    func pausePressed() { gate.pauseByYou(.pill) }
    func resumePressed() {
        // Resume lets new plans run too, whether or not one is waiting here.
        stateLock.withLock {
            holdNext.value = 0
            handingBack = false
        }
        report(.holdNewPlans(false))
        // No plan to resume (a handback, or a plan that already ended): the bar goes back to the agent.
        guard gate.resume() else { return report(.resumed) }
        mailbox.pauseEnded()
        resumed()
    }
    func stopPressed() {
        gate.stop(byYou: true, .pill)
        mailbox.answer("stop")
    }
    func answerPressed(_ answer: String, question: UUID? = nil) {
        guard gate.current == .asking, ["allow", "skip", "stop", "deny"].contains(answer) else { return }
        mailbox.answer(answer, question: question)
    }
    /// The global stop shortcut, the backstop when the tap is not available.
    func hotkeyStop() { gate.stop(byYou: true, .hotkey) }

    /// The bar's End (or Hands off): whatever runs stops, by the person, and the hubs hold new work back.
    func endPressed() {
        gate.stop(byYou: true, .pill)
        mailbox.answer("stop")
        endSoon(by: .person)
    }

    /// Ends the session off the main thread (an idle bar, Hands turned off).
    func endSoon(by: HandsSessionEndedBy) {
        sessionQueue.async { [self] in endSession(by: by) }
    }

    /// The bar's "Pause new plans": the next plan starts paused, until the person resumes it.
    func holdNewPlans(_ on: Bool) {
        if !on { return resumePressed() }
        stateLock.withLock {
            holdNext.value = 1
            if current != nil { gate.pauseByYou(.pill) }
        }
        report(.holdNewPlans(on))
    }

    /// The bar's Show: every window the session tucked away comes back.
    func showTucked() {
        sessionQueue.async { [self] in
            desktop.showAll()
        }
    }

    /// The bar's "Switch to it": macOS keeps that window on another desktop, so Mission Control opens for the
    /// person to go there. This action does not move the window.
    func switchSpacePressed() {
        stateLock.withLock { otherSpacePid = nil }
        report(.otherSpace(app: nil))
        guard liveInput else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Mission Control.app"))
    }

    // MARK: Session

    /// Tells the bar. The person's End holds agents back at the hub, which refuses their work and wakes no bar;
    /// here, what a plan or look that began before the latest End still reports (a step already under way)
    /// never brings the bar back.
    func report(_ fact: HandsSessionFact, during sessionGeneration: Int? = nil) {
        // Queued under the lock, so the bar hears facts and ends in the order they happened.
        stateLock.withLock {
            if let sessionGeneration, sessionGeneration != ends { return }
            let from: Int
            switch fact {
            case .planEnded(_, _, let handback):
                from = planEnds
                if handback && from == ends { handingBack = true }
            case .acting, .asking, .paused: from = planEnds
            default: from = ends
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, from == self.stateLock.withLock({ self.ends }) else { return }
                session?.report(fact)
            }
        }
    }

    /// The bar changed state: remembered for the hub's session commands, and told to it. An end the agent asked
    /// for is not: the hub already said so.
    func sessionChanged(_ event: JSONObject) {
        stateLock.withLock {
            sessionMirror = ["state": event["state"] ?? "off"]
            if let started = event["started_at"] { sessionMirror["started_at"] = started }
        }
        if event.string("state") == "ended", event.string("by") == "agent" { return }
        var update = event
        if personBusy { update["person_busy"] = true }
        sink?.event(update)
    }

    var personBusy: Bool { gate.current == .pausedByYou || holdNext.value != 0 || gate.recentInput }

    func sessionResult() -> JSONObject {
        var out = stateLock.withLock { sessionMirror }
        out["person_busy"] = personBusy
        let opened = desktop.all.filter(\.tidy).count
        if opened > 0 { out["agent_windows"] = opened }
        return out
    }

    /// Only the person can end a running or paused plan. Nil means cleanup was refused.
    @discardableResult
    func endSession(by: HandsSessionEndedBy, tidy: String? = nil) -> JSONObject? {
        // One locked step, against a plan registering (`run`): a plan registered before it is stopped; one that
        // registers after it is new work, and everything it reports reaches the bar after this end. The
        // person's yes to an ask-first app lasts for this session only.
        let closing = stateLock.withLock { () -> (ReturnWindow?, ReturnWindow?, Bool, Int)? in
            if by == .agent || by == .idle {
                guard current == nil, holdNext.value == 0, !handingBack else { return nil }
            }
            if current != nil {
                gate.stop(byYou: true, .pill)
                mailbox.answer("stop")
            }
            holdNext.value = 0
            handingBack = false
            ends += 1
            finderEditor = nil
            sessionMirror = ["state": "ended"]
            allowedApps.removeAll()
            DispatchQueue.main.async { [weak self] in self?.session?.report(.end(by: by)) }
            let saved = (sessionBackTo, sessionWork, mayReturn && !gate.isPaused && !gate.isStopped, ends)
            sessionBackTo = nil
            capturedOrigin = false
            sessionWork = nil
            otherSpacePid = nil
            mayReturn = false
            return saved
        }
        guard let (origin, work, permitted, generation) = closing else { return nil }
        if by != .handsOff, permitted, let origin, let work {
            _ = transfer(from: work, to: origin) {
                self.stateLock.withLock { self.ends == generation && self.current == nil } && !self.gate.recentInput
            }
        }
        let hidden = desktop.end(tidy: tidy)
        menuWatch.stop(forget: true)
        sleepChromium()
        stateLock.withLock { observations.removeAll() }
        let returned = origin.map(isFront) ?? false
        var result: JSONObject = ["state": "ended", "hidden": hidden, "returned": returned]
        if !returned {
            if origin == nil { result["return_reason"] = "No safe starting window was available." }
            else if !permitted || gate.recentInput || by == .handsOff {
                result["return_reason"] = "Focus was left alone after a stop, handoff or change of activity."
            } else if work == nil { result["return_reason"] = "No work window was available to switch back from." }
            else { result["return_reason"] = "The work window lost focus or the original window could not be restored safely." }
        }
        return result
    }

    // MARK: Returning focus

    private struct ReturnWindow {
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

    private func canFocus(_ pid: pid_t, _ id: CGWindowID) -> Bool {
        liveInput || (labWindowFocus && pid == getpid() && HandsGuard.isOwnAllowed(id))
    }

    /// Sample once before binding. Only this unchanged foreground window can
    /// be the source of a deliberate switch at the start of this plan.
    private func captureOrigin() -> ReturnWindow? {
        guard liveInput || labWindowFocus, let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = app.processIdentifier
        guard liveInput || pid == getpid(), !HandsGuard.secureInputOn else { return nil }
        let origin: ReturnWindow? = Self.onOwner(pid) {
            guard let element = HandsAX.focusedWindow(pid: pid), let id = HandsAX.windowID(element),
                  canFocus(pid, id), HandsAX.string(element, kAXSubroleAttribute) == "AXStandardWindow",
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

    private func isFront(_ target: ReturnWindow) -> Bool {
        guard canFocus(target.pid, target.id),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid,
              windowIsVisible(target.id, pid: target.pid) else { return false }
        return Self.onOwner(target.pid) {
            guard let current = HandsAX.focusedWindow(pid: target.pid) else { return false }
            return HandsAX.windowID(current) == target.id && CFEqual(current, target.element)
        }
    }

    private func recordWork(_ bound: Bound) {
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
    private func transfer(from source: ReturnWindow, to target: ReturnWindow, allowed: () -> Bool) -> Bool {
        guard !source.same(as: target), allowed(), !HandsGuard.secureInputOn, isFront(source),
              canFocus(target.pid, target.id),
              let app = NSRunningApplication(processIdentifier: target.pid), !app.isHidden,
              HandsWindows.presence(target.id, pid: target.pid) == true,
              Self.onOwner(source.pid, { HandsWindows.sheetElements(of: source.element).isEmpty }),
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
        let deadline = Date().addingTimeInterval(0.45)
        while allowed() {
            if isFront(target) { return true }
            if Date() >= deadline { break }
            Thread.sleep(forTimeInterval: 0.025)
        }
        return false
    }

    private func returnForReading(since pauses: Int64, input: Int64) -> Bool {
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
    private func resumeWork(_ work: ReturnWindow, input: Int64) -> Bool {
        guard let origin = stateLock.withLock({ sessionBackTo }) else { return false }
        let pauses = gate.observe().pauses
        return transfer(from: origin, to: work) {
            self.gate.isRunning && self.gate.observe().pauses == pauses && self.gate.inputStamp == input &&
                !self.gate.recentInput && self.stateLock.withLock { self.planEnds == self.ends && self.mayReturn }
        }
    }

    /// The bar is nonactivating. A person's Allow authorizes the action,
    /// never a switch away from a different foreground window.
    private struct ApprovalFocus {
        let input: Int64
        let switched: Bool
        let pid: pid_t?
        let window: AXUIElement?
    }

    private func askForApproval() -> ApprovalFocus? {
        guard gate.ask() else { return nil }
        let input = gate.inputStamp
        let switched = returnForReading(since: gate.observe().pauses, input: input)
        let pid = (liveInput || labWindowFocus) ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil
        let window = pid.flatMap { pid in Self.onOwner(pid) { HandsAX.focusedWindow(pid: pid) } }
        return ApprovalFocus(input: input, switched: switched, pid: pid, window: window)
    }

    private func approvalFailure(_ question: ApprovalFocus, resume: Bool) -> String? {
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
    private enum ApprovalPage: Equatable {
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
                    let partial = HandsAX.walk(form ?? current, budget: 0.3, maxNodes: 600, strict: true, includeOffscreen: true) { item, depth, parents in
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
    private final class ApprovedButton {
        let target: JSONObject
        var current: HandsNode

        init(target: JSONObject, current: HandsNode) {
            self.target = target
            self.current = current
        }
    }

    private func matchesApproval(_ page: ApprovalPage, target: AXUIElement, button: ApprovedButton?,
                                 in bound: Bound, verb: String) -> Bool {
        guard page != .unreadable else { return false }
        let element = button?.current.element ?? target
        let live = ApprovalPage.read(element, in: bound.window, verb: verb)
        if live == page { return true }
        // Never retry a changed snapshot or a slow read of an existing
        // control. Only a destroyed handle permits one new, complete read.
        guard live == .unreadable, let button, page.permitsRedraw, HandsAX.isGone(element),
              case .node(let fresh, _) = resolveNow(button.target, in: bound, includeOffscreen: true),
              !CFEqual(fresh.element, element), fresh.enabled, !fresh.secure,
              fresh.fingerprint == button.current.fingerprint, fresh.frame == button.current.frame,
              ApprovalPage.read(fresh.element, in: bound.window, verb: verb) == page else { return false }
        button.current = fresh
        return true
    }

    func backPressed() {
        if gate.isRunning { pausePressed() }
        sessionQueue.async { [self] in
            let (origin, work, generation) = stateLock.withLock { (sessionBackTo, sessionWork, ends) }
            guard let origin, let work else { return }
            _ = transfer(from: work, to: origin) {
                !self.gate.isRunning && self.stateLock.withLock { self.ends == generation }
            }
        }
    }

    /// A window the session works in: one it did not open is the person's (borrowed), and stays theirs.
    private func noteUse(_ bound: Bound, acting: Bool = true) {
        if acting { recordWork(bound) }
        if desktop.window(bound.id)?.pid != bound.pid { desktop.register(bound.id, pid: bound.pid, bundle: bound.bundle, origin: .borrowed) }
        else { desktop.used(bound.id) }
    }

    /// Keeps the session's windows within the budget, never touching the one the plan works in.
    private func tidyDesktop(keep: Bound?) {
        guard tidies else { return }
        desktop.enforce(keep: keep.map { [$0.id] } ?? [])
    }

    private var planId: String? { stateLock.withLock { current } }
    /// A plan is running.
    var isBusy: Bool { planId != nil }
    private var pausedNotified = false

    private func paused(byYou: Bool) {
        guard let planId else { return }
        if byYou { sink?.event(["kind": "human.took_over", "plan_id": planId, "reason": gate.lastReason.text]) }
        report(.paused(byYou: byYou))
    }

    private func resumed() {
        guard let planId else { return }
        sink?.event(["kind": "plan.resumed", "plan_id": planId])
    }

    // MARK: HandsLocalExecutor

    func receive(_ command: JSONObject) {
        let id = command.string("id")
        switch command.string("kind") {
        case "stop":
            let plan = command.string("plan_id")
            let action = command.string("action")
            if planId == plan {
                if action == "pause" {
                    if gate.pauseByAgent() { paused(byYou: false) }
                } else {
                    gate.stop(byYou: false, .agent)
                    mailbox.answer("stop")
                }
            } else {
                stateLock.withLock { earlyStop[plan] = action }
            }
        case "decide":
            if let id = command["plan_id"] as? String, stateLock.withLock({ current }) != id { return }
            mailbox.decide(command["step"] as? Int ?? 0, id: command["question_id"] as? String, command.string("decision"))
        case "look":
            let session = stateLock.withLock { ends }
            lookQueue.async { [self] in
                reply(id) { try look(command["input"] as? JSONObject ?? [:], agent: command["agent"] as? String, session: session) }
            }
        case "preview":
            lookQueue.async { [self] in reply(id) { try preview(command["plan"] as? JSONObject ?? [:], agent: command["agent"] as? String) } }
        case "run":
            runQueue.async { [self] in reply(id) { try run(command) } }
        case "session":
            if command.string("op") == "end" {
                sessionQueue.async { [self] in
                    guard let result = endSession(by: .agent, tidy: command["tidy"] as? String) else {
                        sink?.result(["command_id": id, "ok": true, "result": ["state": "paused"]])
                        return
                    }
                    sink?.result(["command_id": id, "ok": true, "result": result])
                }
            } else {
                report(.touch(agent: command["agent"] as? String))
                reply(id) { sessionResult() }
            }
        default:
            sink?.result(["command_id": id, "ok": false, "error": "unknown_command"])
        }
    }

    struct Failure: Error { let code: String }

    /// Accessibility calls into Foveo's own windows (the sample form) run in this process on the calling
    /// thread, so they must be made on the main thread like any other AppKit work. Other apps are separate
    /// processes and are asked from the executor's own threads.
    /// The hop is a block on the main run loop in every common mode, not the main queue, so it also runs
    /// while a menu, sheet or modal loop of Foveo's own is open.
    /// How deep Hands is in its own work on the main thread (a step's settle pumps the run loop there), so the lab
    /// host's menu button opens its menu only once that work has returned, as a menu in another app would.
    /// Touched on the main thread only.
    static let ownerDepth = HandsAtomic(0)

    static func onOwner<T>(_ pid: pid_t, _ work: () -> T) -> T {
        guard pid == getpid(), !Thread.isMainThread else { return work() }
        return withoutActuallyEscaping(work) { work in
            let hop = HandsHop<T>()
            hop.work = work
            let done = DispatchSemaphore(value: 0)
            let main = CFRunLoopGetMain()
            CFRunLoopPerformBlock(main, CFRunLoopMode.commonModes.rawValue) {
                // Drop every reference to the closure before signalling: it must not outlive this call.
                do {
                    let work = hop.work
                    hop.work = nil
                    ownerDepth.value += 1
                    hop.result = work?()
                    ownerDepth.value -= 1
                }
                done.signal()
            }
            CFRunLoopWakeUp(main)
            done.wait()
            return hop.result!
        }
    }

    private func reply(_ id: String, _ work: () throws -> JSONObject) {
        do { sink?.result(["command_id": id, "ok": true, "result": try work()]) }
        catch let failure as Failure { sink?.result(["command_id": id, "ok": false, "error": String(failure.code.prefix(64))]) }
        catch { sink?.result(["command_id": id, "ok": false, "error": "executor_error"]) }
    }

    // MARK: Targets and binding

    /// The windows an agent may name: documents only, never an app's floating palettes or the phantom
    /// helpers it does not show to Accessibility (while the app has a document to offer instead).
    func windows() -> [HandsWindows.Info] {
        let all = allWindows()
        return HandsWindows.documents(all, kinds: HandsWindows.kinds(all))
    }

    /// Every window an agent may name: the window server's list, without the ones Foveo saw close, plus the
    /// session's windows it tucked away (a hidden app's windows are otherwise left out).
    private func allWindows() -> [HandsWindows.Info] {
        desktop.reconcilePendingMoves()
        var list = HandsWindows.list().filter { !desktop.isTombstone($0.id) }
        let tucked = desktop.parked.filter { window in !list.contains { $0.id == window.id } }
        guard !tucked.isEmpty else { return list }
        let ids = Set(tucked.map(\.id))
        for row in HandsWindows.rows(CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)) {
            guard let number = row[kCGWindowNumber as String] as? Int, ids.contains(CGWindowID(number)),
                  let pid = row[kCGWindowOwnerPID as String] as? Int else { continue }
            let bounds = (row[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .zero
            list.append(HandsWindows.Info(id: CGWindowID(number), pid: pid_t(pid), app: row[kCGWindowOwnerName as String] as? String ?? "",
                                          title: row[kCGWindowName as String] as? String ?? "", bounds: bounds, onScreen: false))
        }
        return list
    }

    func targets() -> [JSONObject] {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let chrome = chromeHands
        let displays = desktop.system.displays()
        var seenFront = false
        return windows().compactMap { info -> JSONObject? in
            guard HandsGuard.stop(pid: info.pid, window: info.id, title: info.title, chromeHands: chrome) == nil else { return nil }
            let visible = info.onScreen && HandsDesktop.display(of: info.bounds, in: displays) != nil
            var target: JSONObject = ["id": "window:\(info.id)", "surface": "mac", "app": String(info.app.prefix(200)), "on_screen": visible,
                                      "width": Int(info.bounds.width.rounded()), "height": Int(info.bounds.height.rounded())]
            if !info.title.isEmpty { target["title"] = String(info.title.prefix(300)) }
            if visible, info.pid == front, !seenFront { target["active"] = true; seenFront = true }
            if let agent = desktop.window(info.id), agent.pid == info.pid {
                target["agent"] = agent.origin.rawValue
                if let parked = agent.parked { target["parked"] = parked.rawValue }
            }
            return target
        }.prefix(200).map { $0 }
    }

    struct Bound {
        let id: CGWindowID
        let pid: pid_t
        let window: AXUIElement
        let app: String
        let bundle: String
        var title: String
        var panel: SavePanel?
        var binding: JSONObject { ["surface": "mac", "app": String(app.prefix(200)), "bundle": bundle, "window": Int(id)] }
    }

    /// A plan that starts with no window: target "mac", or no target and an open first. Its open binds it.
    static func startsUnbound(_ plan: JSONObject) -> Bool {
        let target = plan["target"] as? String
        return target == "mac" || (target == nil && (plan["steps"] as? [JSONObject])?.first?.string("do") == "open")
    }

    /// Verbs that need no window: open, and a wait that only waits.
    static func needsWindow(_ step: JSONObject) -> Bool {
        switch step.string("do") {
        case "open": return false
        case "wait": return step["until"] != nil || step["gone"] != nil
        default: return true
        }
    }

    static let pointerVerbs: Set<String> = ["click_at", "drag", "stroke"]

    /// The window a target names, or the front window. A window on another Space is brought forward first
    /// only for a run. Neither a look nor a preview moves windows.
    private func bind(_ target: String?, bringForward: Bool, reading: Bool = false, keyboardOnly: Bool = false, allowed: () -> Bool = { true }) throws -> Bound {
        let windows = allWindows()
        let chrome = chromeHands
        let info: HandsWindows.Info
        if let target, target != "mac" {
            guard target.hasPrefix("window:"), let number = UInt32(target.dropFirst(7)),
                  let found = windows.first(where: { $0.id == number }) else { throw Failure(code: "window_closed") }
            info = found
        } else {
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            // The front document window, never a palette floating over it.
            let usable = HandsWindows.documents(windows, kinds: HandsWindows.kinds(windows))
                .filter { $0.onScreen && HandsGuard.stop(pid: $0.pid, window: $0.id, title: $0.title, chromeHands: chrome) == nil }
            guard let found = usable.first(where: { $0.pid == front }) ?? usable.first else { throw Failure(code: "no_window") }
            info = found
        }
        // Use the same application identity for the safety checks and the
        // keyboard route. A fresh lookup can omit the bundle during navigation.
        let initialApp = NSRunningApplication(processIdentifier: info.pid)
        let initialBundle = initialApp?.bundleIdentifier ?? ""
        if let stop = HandsGuard.stop(bundle: initialBundle, own: info.pid == getpid(), window: info.id,
                                      title: info.title, chromeHands: chrome) { throw Failure(code: stop.rawValue) }
        // A window the session tucked away comes back before anything else (a preview never moves anything).
        let parked = desktop.window(info.id).flatMap { $0.pid == info.pid && $0.tidy ? $0 : nil }
        if reading, !bringForward, let state = parked?.parked, !info.onScreen {
            throw Failure(code: state == .space ? "other_space" : "window_parked")
        }
        let minimized = parked?.parked == .minimized ? parked?.minimizedElement : nil
        let needsRestore = !info.onScreen || minimized != nil
        let activated = needsRestore && bringForward && activateWindow(pid: info.pid, window: info.id, element: minimized, allowed: allowed)
        if bringForward, needsRestore, !activated, parked?.parked != nil, allowed() {
            throw Failure(code: "window_parked")
        }
        // A preview changes nothing, so it never switches an app's page accessibility on.
        let readingPage = (bringForward || (reading && info.onScreen)) && allowed()
        if readingPage { wake(info.pid) }
        let found: (AXUIElement, String)? = Self.onOwner(info.pid) {
            let listed = HandsWindows.element(for: info.id, pid: info.pid)
            if let minimized, let listed, !CFEqual(minimized, listed) { return nil }
            guard let element = listed ?? minimized, HandsAX.pid(element) == info.pid,
                  HandsAX.windowID(element) == info.id else { return nil }
            HandsAX.setTimeout(element)
            return (element, HandsAX.string(element, kAXTitleAttribute) ?? info.title)
        }
        // The app may already be awake while a new tab or window still has no renderer tree.
        if readingPage, let (element, _) = found,
           isChromium(info.pid) || Self.webBrowsers.contains(HandsWindows.bundleID(info.pid)) {
            // The address bar on a blank tab is ready before any web page.
            // Avoid waiting on a renderer that this keyboard plan never uses.
            let inToolbar = keyboardOnly && HandsAX.focusedElement(pid: info.pid).flatMap { HandsAX.node($0) }.map {
                $0.focused && HandsAX.belongs($0.element, to: element) && Self.browserToolbar($0, bundle: HandsWindows.bundleID(info.pid))
            } == true
            if !inToolbar { waitForWebArea(element, pid: info.pid, allowed: allowed) }
        }
        guard let (element, title) = found else {
            if minimized != nil { throw Failure(code: "window_parked") }
            if HandsWindows.presence(info.id, pid: info.pid) == false {
                desktop.tombstone(info.id)
                throw Failure(code: "window_closed")
            }
            guard Self.onOwner(info.pid, { HandsWindows.respondingWindows(info.pid) != nil }) else {
                throw Failure(code: "app_not_responding")
            }
            guard !info.onScreen else { throw Failure(code: "unsupported") }
            // WindowServer can briefly omit a browser during handback. An
            // inaccessible window alone does not establish a Space change.
            guard parked?.parked == .space else {
                if NSRunningApplication(processIdentifier: info.pid)?.isHidden == true {
                    throw Failure(code: "app_hidden")
                }
                throw Failure(code: "window_not_visible")
            }
            if activated || (bringForward && liveInput) {
                let here = HandsWindows.list().contains { $0.pid == info.pid && $0.onScreen && $0.id != info.id }
                // macOS kept the app on this desktop: the person can go to the other one from the bar.
                if here {
                    stateLock.withLock { otherSpacePid = info.pid }
                    report(.otherSpace(app: NSRunningApplication(processIdentifier: info.pid)?.localizedName ?? info.app))
                }
            }
            throw Failure(code: "other_space")
        }
        let app = NSRunningApplication(processIdentifier: info.pid)
        let currentBundle = app?.bundleIdentifier ?? ""
        guard initialApp?.isTerminated != true, app?.isTerminated != true,
              initialBundle.isEmpty || currentBundle.isEmpty || currentBundle == initialBundle else {
            throw Failure(code: "window_changed")
        }
        let bundle = currentBundle.isEmpty ? initialBundle : currentBundle
        if let stop = HandsGuard.stop(bundle: bundle, own: info.pid == getpid(), window: info.id,
                                      title: title, chromeHands: chrome) { throw Failure(code: stop.rawValue) }
        if !info.onScreen, bringForward {
            _ = activateWindow(pid: info.pid, window: info.id, element: element, allowed: allowed)
        }
        if bringForward, desktop.window(info.id)?.parked != nil, windowIsVisible(info.id, pid: info.pid) {
            desktop.shown(info.id)
        }
        return Bound(id: info.id, pid: info.pid, window: element, app: app?.localizedName ?? info.app,
                     bundle: bundle, title: title)
    }

    private func windowIsVisible(_ id: CGWindowID, pid: pid_t) -> Bool {
        HandsWindows.list().contains { $0.id == id && $0.pid == pid && $0.onScreen }
    }

    /// The one way a window comes forward, for an open, a bind and a window the session tucked away: back from
    /// hidden or minimized, its app activated, the window raised and made main (so macOS switches to its
    /// Space), then a short wait for it to show. Never in tests or Foveo Dev (no live input): nothing there
    /// may take focus.
    @discardableResult
    private func activateWindow(pid: pid_t, window: CGWindowID, element: AXUIElement?, allowed: () -> Bool = { true }) -> Bool {
        // A Stop (or Pause) that already landed means nothing comes forward.
        guard allowed() else { return false }
        if tidies, let entry = desktop.window(window), entry.pid == pid, entry.parked != nil {
            HandsSynthetic.lastActivation.value = HandsClockNs.now()
            return desktop.unpark(window, reserve: true) { restored in
                guard restored.pid == pid, restored.id == window else { return false }
                return bringForward(pid: pid, window: window, element: restored.minimizedElement ?? element, allowed: allowed)
            }
        }
        return liveInput && bringForward(pid: pid, window: window, element: element, allowed: allowed)
    }

    private func bringForward(pid: pid_t, window: CGWindowID, element: AXUIElement?, restoreMinimized: Bool = true, allowed: () -> Bool) -> Bool {
        guard allowed() else { return false }
        if liveInput, pid != getpid() {
            HandsSynthetic.lastActivation.value = HandsClockNs.now()
            if !restoreMinimized, let element {
                // Select the exact document before activating a multi-window
                // app. If that fails, only an exact window-manager focus is safe.
                let selected = AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue) == .success
                    || HandsAX.focusedWindow(pid: pid).map { CFEqual($0, element) } == true
                guard allowed() else { return false }
                if !selected {
                    guard desktop.spaces()?.focus(window, pid: pid, allowed: allowed) == true else { return false }
                }
            }
            guard allowed() else { return false }
            NSRunningApplication(processIdentifier: pid)?.activate(options: [])
        }
        if canFocus(pid, window), let element, allowed() {
            Self.onOwner(pid) {
                guard allowed(), HandsAX.windowID(element) == window else { return }
                // A minimized window comes back first; activating its app never does that by itself.
                if restoreMinimized, HandsAX.attribute(element, kAXMinimizedAttribute) as? Bool == true {
                    AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                }
                guard allowed() else { return }
                _ = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
                guard allowed() else { return }
                AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
            }
        }
        if liveInput, allowed(), !windowIsVisible(window, pid: pid) {
            _ = desktop.spaces()?.focus(window, pid: pid, allowed: allowed)
        }
        let end = Date().addingTimeInterval(1.5)
        while Date() < end && allowed() {
            if windowIsVisible(window, pid: pid) { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    static let manualAccessibility = "AXManualAccessibility"

    /// A Chromium browser (Chrome, Dia, Arc, Edge, Brave, Vivaldi, Opera) or an Electron app: one that builds its
    /// page accessibility only when asked. Told by what it ships, never by a list of bundle ids: Electron's
    /// framework, or any framework holding a renderer helper app (Versions/*/Helpers/* Helper (Renderer).app).
    static func isChromiumShell(_ bundleURL: URL, fileManager: FileManager = .default) -> Bool {
        let frameworks = bundleURL.appendingPathComponent("Contents/Frameworks")
        if fileManager.fileExists(atPath: frameworks.appendingPathComponent("Electron Framework.framework").path) { return true }
        let list = { (url: URL) in (try? fileManager.contentsOfDirectory(atPath: url.path)) ?? [] }
        for framework in list(frameworks) where framework.hasSuffix("Framework.framework") {
            let versions = frameworks.appendingPathComponent(framework).appendingPathComponent("Versions")
            for version in list(versions) where version != "Current" {
                let helpers = versions.appendingPathComponent(version).appendingPathComponent("Helpers")
                if list(helpers).contains(where: { $0.hasSuffix("Helper (Renderer).app") }) { return true }
            }
        }
        return false
    }

    /// The first time an agent looks at or acts in a Chromium shell's window this session: AXManualAccessibility
    /// on for that app, so its page shows to Accessibility. Never `AXEnhancedUserInterface` (it breaks window
    /// managers and animations). An app where it is already on is left alone, and never switched off later.
    /// True when Foveo switched it on just now.
    @discardableResult
    private func wake(_ pid: pid_t) -> Bool {
        chromiumLock.lock()
        defer { chromiumLock.unlock() }
        guard pid != getpid(), stateLock.withLock({ () -> Bool in
            guard chromiumChecked[pid] == nil else { return false }
            chromiumChecked[pid] = false
            return true
        }) else { return false }
        guard let appInfo = NSRunningApplication(processIdentifier: pid),
              HandsWindows.browsers.contains(appInfo.bundleIdentifier ?? "") ||
              appInfo.bundleURL.map({ Self.isChromiumShell($0) }) == true else { return false }
        stateLock.withLock { chromiumChecked[pid] = true }
        let app = AXUIElementCreateApplication(pid)
        HandsAX.setTimeout(app, HandsAX.wakeTimeout)
        // Stock Chromium requests native AX when a reader asks for the application's role.
        _ = HandsAX.string(app, kAXRoleAttribute)
        if (HandsAX.attribute(app, Self.manualAccessibility) as? Bool) == true { return false }
        guard AXUIElementSetAttributeValue(app, Self.manualAccessibility as CFString, kCFBooleanTrue) == .success else { return false }
        stateLock.withLock { chromiumWoken[pid] = Date() }
        Log.app.notice("hands.chromium.on")
        return true
    }

    /// This session found the app to be a Chromium browser or an Electron app.
    private func isChromium(_ pid: pid_t) -> Bool { stateLock.withLock { chromiumChecked[pid] == true } }

    /// Chromium enables basic web accessibility when its contents view's role
    /// is read. Ask explicitly, then read fresh descendants in the bound window.
    /// A bare AXWebArea can appear before the page it represents.
    private func waitForWebArea(_ window: AXUIElement, pid: pid_t, allowed: () -> Bool) {
        let until = ProcessInfo.processInfo.systemUptime + 1.2
        let chromium = isChromium(pid)
        if chromium {
            let app = AXUIElementCreateApplication(pid)
            HandsAX.setTimeout(app)
            _ = HandsAX.string(app, kAXRoleAttribute)
        }
        while allowed() {
            var ready = false
            HandsAX.walk(window, budget: 0.14, maxNodes: 1000, includeOffscreen: true) { node, _, _ in
                if ready { return false }
                if chromium, node.axRole == "AXScrollArea" { _ = HandsAX.string(node.element, kAXRoleAttribute) }
                if node.axRole == "AXWebArea" {
                    ready = !node.children.isEmpty && HandsAX.attribute(node.element, "AXLoaded") as? Bool != false
                    return false
                }
                // A large toolbar or tab strip cannot contain the active page.
                return node.axRole != "AXToolbar"
            }
            if ready || ProcessInfo.processInfo.systemUptime >= until { return }
            Thread.sleep(forTimeInterval: 0.04)
        }
    }

    /// The session ended: AXManualAccessibility off again in every app Foveo switched it on in (an app that
    /// ignores the reset keeps it until it quits). Apps something else switched on were never listed.
    private func sleepChromium() {
        chromiumLock.lock()
        defer { chromiumLock.unlock() }
        let woken = stateLock.withLock { () -> [pid_t] in
            defer { chromiumWoken.removeAll(); chromiumChecked.removeAll() }
            return Array(chromiumWoken.keys)
        }
        for pid in woken where NSRunningApplication(processIdentifier: pid) != nil {
            let app = AXUIElementCreateApplication(pid)
            HandsAX.setTimeout(app, HandsAX.wakeTimeout)
            AXUIElementSetAttributeValue(app, Self.manualAccessibility as CFString, kCFBooleanFalse)
        }
        if !woken.isEmpty { Log.app.notice("hands.chromium.off") }
    }

    // MARK: Look

    struct Outline {
        var text: String
        var partial: Bool
        var size: CGSize?
        /// A text value was cut short somewhere in it.
        var truncated = false
    }

    /// How long a text value may run in a line: compact keeps outlines small, full shows far more.
    static func valueLimit(full: Bool) -> Int { full ? 2000 : 200 }

    /// Static text worth a line in a compact look (a calculator's display, a status readout), at most this many.
    static let compactTexts = 30

    /// A radio's label is often just Yes or No. Name its enclosing
    /// question without reading sibling values or changing the selector.
    private static func questionLabel(_ node: HandsNode, parents: [HandsNode]) -> String {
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
    private func line(_ node: HandsNode, ref: String, focused: Bool = false, full: Bool = false, place: String? = nil, truncated: inout Bool) -> String {
        let limit = Self.valueLimit(full: full)
        let value = node.secure ? nil : node.valueText.flatMap { $0.isEmpty ? nil : $0 }
        // Static text named by its own text shows that text once, at the value's length.
        let textOnly = node.role == "text" && value.map { HandsAX.clean($0) == node.name } == true
        let shownName: (text: String, cut: Bool) = textOnly ? HandsAX.cutLines(value ?? "", limit) : (HandsAX.escaped(HandsAX.cut(node.name, 80).text), false)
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
    private func line(_ node: HandsNode, ref: String) -> String {
        var cut = false
        return line(node, ref: ref, truncated: &cut)
    }

    private func outline(_ bound: Bound, scope: AXUIElement? = nil, find: String? = nil, match: HandsText.Mode = .contains, full: Bool = false,
                         maxChars: Int = 4800) -> Outline {
        Self.onOwner(bound.pid) { outlineNow(bound, scope: scope, find: find, match: match, full: full, maxChars: maxChars) }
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
        let match: HandsText.Mode
        var texts = 0
        var truncated = false
        /// Controls listed (a look's header counts them).
        var controls = 0
        init(focused: AXUIElement?, browser: Bool = false, match: HandsText.Mode = .contains) {
            self.focused = focused
            self.browser = browser
            self.match = match
        }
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
    private static func browserStrip(_ node: HandsNode) -> Bool {
        if node.role == "tablist" { return true }
        guard ["group", "list", "toolbar", "tree", "table", ""].contains(node.role) else { return false }
        let hint = (node.identifier + " " + node.name).lowercased().filter(\.isLetter)
        return ["tabstrip", "tabbar", "tablist", "pinnedtabs", "pinnedtabgroup"].contains(where: { hint.contains($0) })
            || ["tabs", "pinned", "pins"].contains(node.name.lowercased())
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
            if node.axRole == "AXWebArea", !node.children.isEmpty,
               HandsAX.attribute(node.element, "AXLoaded") as? Bool != false { state.pageReady = true }
            if state.browser, node.visibleSubset { state.visibleSubset = true }
            let page = parents.contains { $0.axRole == "AXWebArea" }
            if hideTabs, !page, node.axRole != "AXWebArea" {
                if Self.browserStrip(node) {
                    strips[HandsRefs.AXElementKey(element: node.element)] = node
                    return true
                }
                let strip = parents.reversed().lazy.compactMap { strips[HandsRefs.AXElementKey(element: $0.element)] }.first
                // Some sidebars expose pinned pages as plain buttons or rows.
                if node.role == "tab" || node.describedAsTab || (strip != nil && ["button", "radio", "row"].contains(node.role)) {
                    let owner = strip ?? parents.last ?? node
                    let key = HandsRefs.AXElementKey(element: owner.element)
                    let index = stripIndex[key] ?? summaries.count
                    if index == summaries.count {
                        summaries.append(TabSummary(root: owner))
                        stripIndex[key] = index
                    }
                    if node.role == "tab" || node.describedAsTab {
                        summaries[index].tabs += 1
                        if node.selected { summaries[index].selected.append(node.name) }
                    } else {
                        summaries[index].otherItems += 1
                    }
                    return false
                }
                if strip != nil { return true }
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
            var text = String(repeating: "  ", count: min(level, 8) + 1)
                + line(node, ref: refs.register(node, parent: parents.last?.element), focused: focused, full: full, place: place, truncated: &state.truncated)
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
                } else if node.subrole == "AXCloseButton" {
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
            let droppable = compact && !surface && !node.selected && HandsLookNoise.dropped(role: node.role, name: node.name, value: node.valueText, focused: focused, checked: node.checked,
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

    private func outlineNow(_ bound: Bound, scope: AXUIElement?, find: String?, match: HandsText.Mode = .contains, full: Bool, maxChars: Int) -> Outline {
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
        if state.browser { state.windowOrigin = HandsAX.point(HandsAX.attribute(bound.window, kAXPositionAttribute)) }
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
        let main = lines(scope ?? bound.window, want: want, full: full, budget: 0.25, state: state,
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
            for overlay in overlays.prefix(4) {
                guard let node = HandsAX.node(overlay) else { continue }
                let kind = node.axRole == "AXPopover" ? "popover" : "sheet"
                var first = [String]()
                var priority = [AXUIElement]()
                if let panel = bound.panel, CFEqual(overlay, panel.sheet), want == nil {
                    priority = panel.leadingControls()
                    for item in priority {
                        guard let control = HandsAX.node(item) else { continue }
                        first.append("  " + line(control, ref: refs.register(control), focused: CFEqual(item, panel.field),
                                                 full: full, truncated: &state.truncated))
                    }
                    state.listedFocus = true
                }
                let found = lines(overlay, want: want, full: full, budget: 0.15, state: state) { child, _ in
                    priority.contains { CFEqual(child.element, $0) }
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
        return Outline(text: out.joined(separator: "\n"), partial: partial || more > 0, size: sizeNow(bound), truncated: state.truncated)
    }

    /// The app's floating palettes on this Space, by Accessibility. Never Foveo's own pill: in Foveo's own
    /// sample window only the windows Hands may drive count.
    private func palettesNow(_ bound: Bound) -> [(id: CGWindowID, element: AXUIElement, title: String)] {
        let app = AXUIElementCreateApplication(bound.pid)
        HandsAX.setTimeout(app)
        // Only palettes on screen now: a board's tools the app keeps after going back to its gallery are
        // not there to use.
        let shown = Set(HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
            .compactMap { ($0[kCGWindowNumber as String] as? Int).map(CGWindowID.init) })
        return (HandsAX.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).compactMap { window in
            guard let id = HandsAX.windowID(window), id != bound.id, shown.contains(id), bound.pid != getpid() || HandsGuard.isOwnAllowed(id),
                  HandsWindows.paletteSubroles.contains(HandsAX.string(window, kAXSubroleAttribute) ?? "") else { return nil }
            return (id, window, HandsAX.string(window, kAXTitleAttribute) ?? "")
        }
    }

    /// Record every visible candidate before dispatch, including ones whose
    /// owner is unclear. A later ownership check cannot make an old menu new.
    private func visibleMenuCandidates(_ bound: Bound) -> [AXUIElement] {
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
    private func keyboardMenu(_ bound: Bound, observedOnly: Bool = false, includeLastPress: Bool = false) -> Outcome? {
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
    private func focusedPageMenu(_ focus: AXUIElement, in bound: Bound) -> (HandsMenuWatch.Opened, AXUIElement)? {
        guard Self.webBrowsers.contains(bound.bundle),
              let entry = menuWatch.menus(pid: bound.pid).first(where: {
                  HandsAX.string($0.menu, kAXRoleAttribute) == "AXMenu" && HandsAX.isInside(focus, $0.menu)
              }), let page = Self.webArea(bound.window), HandsAX.isInside(entry.menu, page) else { return nil }
        return (entry, page)
    }

    @discardableResult
    private func checkDismissal(_ entry: HandsMenuWatch.Opened, page: AXUIElement, in bound: Bound) -> Bool {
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
    private func rememberMenuOwner(_ bound: Bound) {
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
    private func menusNow(_ bound: Bound) -> [AXUIElement] {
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

    /// Where a scroll is the person taking over: the bound window, its palettes and sheets, and Foveo's own
    /// windows (the pill among them). Global points, top-left origin.
    private func scrollZones(_ bound: Bound) -> [CGRect] {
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
    private func companions(_ bound: Bound) -> Set<CGWindowID> {
        let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        let subroles = Self.onOwner(bound.pid) { HandsWindows.subroles(bound.pid) }
        let sheets = Self.onOwner(bound.pid) { HandsWindows.sheetIDs(of: bound.window, pid: bound.pid, rows: rows) }
        return HandsWindows.companions(of: bound.id, pid: bound.pid, rows: rows, subroles: subroles)
            .filter { bound.pid != getpid() || HandsGuard.isOwnAllowed($0) }
            .union(sheets)
    }

    /// A ref's element is in this window (a sheet attached to it included: macOS gives a sheet a window
    /// number of its own), or one of its companions.
    /// A window number that cannot be read proves nothing: then only the element's place in the tree counts.
    private func belongs(_ element: AXUIElement, to bound: Bound) -> Bool {
        if let panel = bound.panel, CFEqual(element, panel.field) { return panel.current(bound) }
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
        for root in [bound.window] + palettesNow(bound).map(\.element) + menusNow(bound) {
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
    private func resolveRefNow(_ ref: String, in bound: Bound, rebound: ((String) -> Void)? = nil) -> Result<HandsNode, HandsRefs.Failure> {
        let found = refsLock.withLock { refs.resolve(ref, relocate: { self.relocateNow($0, in: bound) }, rebound: rebound) }
        if case .success(let node) = found, !belongs(node.element, to: bound) { return .failure(.staleRef) }
        return found
    }

    private func look(_ input: JSONObject, agent: String?, session: Int, retrying previous: Bound? = nil) throws -> JSONObject {
        guard stateLock.withLock({ ends == session }) else { throw Failure(code: "session_ended") }
        if previous == nil { report(.touch(agent: agent), during: session) }
        var bound = try bind(input["target"] as? String, bringForward: false, reading: input["menu_path"] == nil)
        if let previous, previous.pid != bound.pid || previous.id != bound.id || !CFEqual(previous.window, bound.window) {
            throw Failure(code: "window_changed")
        }
        let inspectPanel = input["menu_path"] == nil && input.string("detail") != "image" && input["scope"] == nil
        var pendingSheet: AXUIElement?
        if inspectPanel {
            let previous = stateLock.withLock { observations[bound.id]?.matching(bound)?.panel }
            bound.panel = Self.onOwner(bound.pid) { SavePanel.read(bound, previous: previous) }
            // A look may race the picker opening. Preserve the same parent
            // for the next look, without permitting input into an unknown child.
            if bound.panel == nil, let previous, previous.location == nil,
               Self.onOwner(bound.pid, { previous.attached(bound) && !HandsWindows.sheetElements(of: previous.sheet).isEmpty }) {
                pendingSheet = previous.sheet
            }
        }
        noteUse(bound, acting: false)
        if previous == nil { report(.looking(app: bound.app, planning: false, agent: agent), during: session) }
        defer { if previous == nil { report(.lookDone, during: session) } }
        var scope: AXUIElement?
        if let ref = input["scope"] as? String {
            switch Self.onOwner(bound.pid, { resolveRefNow(ref, in: bound) }) {
            case .success(let node): scope = node.element
            case .failure(let failure): throw Failure(code: failure.rawValue)
            }
        }
        let beforeSize = windowFrame(bound)?.size
        let maxChars = (input["max_tokens"] as? Int ?? 1200) * 4
        let pictureOnly = input.string("detail") == "image"
        let result: Outline
        if let path = input["menu_path"] as? [String] {
            guard scope == nil, input["find"] == nil, !pictureOnly else { throw Failure(code: "invalid_input") }
            let items = try Self.onOwner(bound.pid) { () -> HandsApplicationMenu.Items in
                guard menuWindow(bound) else { return .failure(Failure(code: "focus_elsewhere")) }
                let choices = HandsApplicationMenu.choices(pid: bound.pid, path: path)
                guard menuWindow(bound) else { return .failure(Failure(code: "focus_elsewhere")) }
                return choices
            }.get()
            let lines = items.map { $0.name + ($0.children.isEmpty ? "" : " ›") + ($0.enabled ? "" : " (disabled)") }
            let text = lines.joined(separator: "\n")
            result = Outline(text: HandsAX.cap(text, maxChars), partial: text.utf16.count > maxChars, size: beforeSize)
        } else {
            result = pictureOnly ? Outline(text: "", partial: false, size: windowFrame(bound)?.size) : outline(bound, scope: scope, find: input["find"] as? String, match: HandsText.Mode(input["match"]),
                             full: input.string("detail") == "full", maxChars: maxChars)
        }
        let generation = refsLock.withLock { refs.generation }
        var out: JSONObject = ["generation": generation, "binding": bound.binding, "outline": result.text]
        if result.partial { out["partial"] = true }
        if result.truncated { out["truncated"] = true }
        if let size = result.size {
            out["width"] = Int(size.width.rounded())
            out["height"] = Int(size.height.rounded())
        }
        let request = HandsShot.Request(input["image"]) ?? (pictureOnly ? .window : nil)
        var captured: HandsShot.Shot?
        if let request {
            switch picture(bound, request) {
            case .success(let shot):
                out["image"] = shot.url
                out["image_meta"] = shot.meta
                captured = shot
            case .failure(let failure): out["outline"] = result.text + "\n" + failure.note
            }
        }
        let afterSize = windowFrame(bound)?.size
        let stable = beforeSize == afterSize && (captured == nil || captured?.window == afterSize)
        try stateLock.withLock {
            guard session == ends else { throw Failure(code: "session_ended") }
            let old = observations[bound.id]?.matching(bound)
            let kept = request == nil && old?.size == afterSize ? old?.picture : nil
            var panel = inspectPanel ? bound.panel : old?.panel
            if let pendingSheet, var parent = old?.panel, CFEqual(parent.sheet, pendingSheet), parent.location == nil {
                parent.needsLook = true
                panel = parent
            }
            observations[bound.id] = Observation(pid: bound.pid, window: bound.window, size: stable ? afterSize : .zero,
                generation: generation, picture: stable ? captured.map { Picture(map: $0.map) } ?? kept : nil, panel: panel)
        }
        if !stable {
            // A passive semantic read can straddle the handback animation.
            // Re-read once in the same window, never repeat input or a picture.
            if previous == nil, request == nil, input["menu_path"] == nil {
                var same = input
                same["target"] = "window:\(bound.id)"
                return try look(same, agent: agent, session: session, retrying: bound)
            }
            throw Failure(code: afterSize == nil ? "window_not_visible" : "window_resized")
        }
        if let overlay = overlay(bound) { out["overlays"] = [overlay] }
        return out
    }

    /// The session bar where it covers the window, in points from the window's top-left, so an agent reading
    /// a picture knows what is Foveo's.
    private func overlay(_ bound: Bound) -> JSONObject? {
        guard let pill = gate.pillFrame, let window = windowFrame(bound) else { return nil }
        let over = pill.intersection(window)
        guard !over.isNull, over.width > 0, over.height > 0 else { return nil }
        let rect: JSONObject = ["x": Double(over.minX - window.minX), "y": Double(over.minY - window.minY),
                                "width": Double(over.width), "height": Double(over.height)]
        return ["kind": "foveo_pill", "rect": rect]
    }

    /// The window (or a crop around one ref) as a JPEG data URL, password fields blacked out.
    private func picture(_ bound: Bound, _ request: HandsShot.Request) -> Result<HandsShot.Shot, HandsShot.Failure> {
        // Accessibility can return a complete toolbar and no page, or omit a
        // painted aria-hidden input. Only the browser executor can check the DOM.
        guard !Self.webBrowsers.contains(bound.bundle), !isChromium(bound.pid) else { return .failure(.webContent) }
        guard let frame = windowFrame(bound) else { return .failure(.notOnScreen) }
        var crop: CGRect?
        if case .crop(let ref) = request {
            guard case .success(let node) = Self.onOwner(bound.pid, { resolveRefNow(ref, in: bound) }), let box = node.frame else {
                return .failure(.cropGone)
            }
            crop = box
        }
        guard let area = HandsShot.area(window: frame, crop: crop) else { return .failure(.cropGone) }
        struct Coverage: Equatable {
            var masks = [CGRect]()
            var windows = Set<CGWindowID>()
            var menuFrames = [CGRect]()
        }
        // Re-read the same roots before encoding. A late web view, changed
        // field, incomplete walk or moved palette invalidates the entire frame.
        func coverage() -> Result<Coverage, HandsShot.Failure> {
            Self.onOwner(bound.pid) {
                var found = Coverage()
                let palettes = palettesNow(bound)
                let menus = menusNow(bound)
                found.windows = Set([bound.id] + palettes.map(\.id))
                for menu in menus {
                    guard let origin = HandsAX.point(HandsAX.attribute(menu, kAXPositionAttribute)),
                          let size = HandsAX.size(HandsAX.attribute(menu, kAXSizeAttribute)) else { return .failure(.menuUnavailable) }
                    found.menuFrames.append(CGRect(origin: origin, size: size))
                }
                for root in [bound.window] + palettes.map(\.element) + menus {
                    var unsafe: HandsShot.Failure?
                    let cut = HandsAX.walk(root, budget: 1, maxNodes: 20_000, strict: true, includeOffscreen: true) { node, _, _ in
                        if ["AXWebArea", "AXWebView"].contains(node.axRole) { unsafe = .webContent }
                        if node.secure {
                            if let box = node.frame, !box.isEmpty { found.masks.append(box) }
                            else { unsafe = .unchecked }
                        }
                        return unsafe == nil
                    }
                    if let unsafe { return .failure(unsafe) }
                    if cut { return .failure(.unchecked) }
                }
                return .success(found)
            }
        }
        let checked: Coverage
        switch coverage() {
        case .failure(let reason): return .failure(reason)
        case .success(let found): checked = found
        }
        guard CGPreflightScreenCaptureAccess() else { return .failure(.screenRecording) }
        // The app's own open context or pop-up menus over the area are in the picture too: they show on screen.
        let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        let visibleMenus = checked.menuFrames.filter { area.intersects($0) }
        let menus = HandsShot.menuWindows(rows, pid: bound.pid, area: area, menus: visibleMenus)
        guard menus.count == visibleMenus.count else { return .failure(.menuUnavailable) }
        let generation = refsLock.withLock { refs.generation }
        return HandsShot.capture(window: bound.id, frame: frame, generation: generation, pid: bound.pid, windows: checked.windows.union(menus),
                                 area: area, masks: checked.masks) {
            windowFrame(bound) == frame && (try? coverage().get()) == checked
        }
    }

    // MARK: Resolving targets at the moment a step runs

    enum Resolved {
        /// The control, and its ref now (for a ref from a look already let go, its current form).
        case node(HandsNode, ref: String)
        case failed(String, candidates: [String])
    }

    private func searchesOffscreen(_ step: JSONObject, in bound: Bound) -> Bool {
        let verb = step.string("do")
        if verb == "scroll" { return step["by"] == nil }
        return Self.webBrowsers.contains(bound.bundle) && ["fill", "type", "select_text", "focus"].contains(verb)
    }

    private func resolve(_ target: JSONObject, in bound: Bound, includeOffscreen: Bool = false) -> Resolved {
        Self.onOwner(bound.pid) { resolveNow(target, in: bound, includeOffscreen: includeOffscreen) }
    }

    /// The roots a name, value or text target is looked for in: an open menu first (it is on top), then the
    /// window and its floating palettes, or only inside `within`.
    private func rootsNow(_ target: JSONObject, in bound: Bound) -> Result<[AXUIElement], HandsRefs.Failure> {
        guard let within = target["within"] as? String else { return .success(menusNow(bound) + [bound.window] + palettesNow(bound).map(\.element)) }
        return resolveRefNow(within, in: bound).map { [$0.element] }
    }

    private func resolveNow(_ target: JSONObject, in bound: Bound, includeOffscreen: Bool = false) -> Resolved {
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
    private func nearNow(_ target: JSONObject, in bound: Bound) -> (wanted: JSONObject?, near: [JSONObject]) {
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
    private func renamedNow(_ ref: String, in bound: Bound) -> String? {
        guard let number = HandsRefs.number(ref),
              let node = refsLock.withLock({ refs.current(ref) }), belongs(node.element, to: bound) else { return nil }
        let now = refsLock.withLock { refs.register(node) }
        let name = node.name.isEmpty ? "" : " '\(HandsAX.clean(node.name, 60).replacingOccurrences(of: "'", with: "’"))'"
        return "e\(number) is now \(node.role.isEmpty ? "element" : node.role)\(name) [\(now)]"
    }

    /// What a plan that stopped early says about the window by default: a header, then where the failed control
    /// sits (two levels of ancestors and up to 6 controls either side), or the near list. At most 1,200 characters.
    private func compactContextNow(_ bound: Bound, node: HandsNode?, ref: String?, near: [JSONObject]) -> String {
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

    private func presence(_ target: JSONObject, _ bound: Bound) -> Presence {
        Self.onOwner(bound.pid) { presenceNow(target, bound) }
    }

    private func presenceNow(_ target: JSONObject, _ bound: Bound) -> Presence {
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
        for root in roots where count < need {
            let partial = HandsAX.walk(root, budget: 0.4) { node, _, _ in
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

    // MARK: Preview

    private static let typing: Set<String> = ["fill", "type", "key", "select", "select_text"]

    /// A matching label in a different app, including a lookalike bundle,
    /// never earns the document layout exception. Keep ask-first policy intact.
    private func menuTier(_ step: JSONObject, in bound: Bound) -> String {
        guard HandsRules.layoutMenu(step, in: bound.bundle),
              let app = NSRunningApplication(processIdentifier: bound.pid),
              app.bundleIdentifier == bound.bundle, app.bundleURL?.path == "/System/Applications/TextEdit.app" else { return "submit" }
        return "write"
    }

    /// TextEdit can accept AXPress before it updates the Format menu. Read the
    /// same document's menu again, never press again to find out what happened.
    private func layoutResult(_ step: JSONObject, in bound: Bound) -> Outcome {
        guard let path = step["path"] as? [String], let original = path.last else { return Outcome(effect: "sent") }
        let parent = Array(path.dropLast())
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(1)
        while clock.now < deadline, gate.isRunning, keyboardWindow(bound) {
            guard case .success(let choices) = HandsApplicationMenu.choices(pid: bound.pid, path: parent) else { break }
            let layouts = choices.filter { item in
                HandsRules.layoutMenu(["do": "menu", "path": parent + [item.name]], in: bound.bundle)
            }
            if layouts.count == 1, let next = layouts.first, next.name != original, next.enabled,
               next.children.isEmpty, !next.childrenFailed, keyboardWindow(bound), gate.isRunning {
                return Outcome(effect: "confirmed", evidence: "title_changed")
            }
            Thread.sleep(forTimeInterval: 0.04)
        }
        return Outcome(effect: "sent")
    }

    private func tier(_ step: JSONObject, _ node: HandsNode?) -> String {
        if node?.secure == true, Self.typing.contains(step.string("do")) || step.string("do") == "focus" { return "blocked" }
        // The name, and everything else the control says it is (title, description, tooltip).
        var label = node.map { $0.name + " " + $0.said } ?? HandsRules.targetLabel(step)
        if step.string("do") == "select" { label += " " + step.string("option") }
        if HandsRules.submitWordVerbs.contains(step.string("do")), HandsRules.words(label).contains(where: HandsRules.submitWords.contains) { return "submit" }
        return HandsRules.verbTiers[step.string("do")] ?? "write"
    }

    private func preview(_ plan: JSONObject, agent: String? = nil) throws -> JSONObject {
        let steps = plan["steps"] as? [JSONObject] ?? []
        var bound: Bound?
        var binding: JSONObject = ["surface": "mac"]
        if !Self.startsUnbound(plan) {
            do {
                bound = try bind(plan["target"] as? String, bringForward: false)
                binding = bound!.binding
            } catch let failure as Failure where ["other_space", "window_parked", "app_hidden", "window_not_visible"].contains(failure.code) {
                // On another Space: the run brings it forward. Its refs resolve then.
                if let target = plan["target"] as? String, let number = UInt32(target.dropFirst(7)),
                   let info = allWindows().first(where: { $0.id == number }) {
                    binding = ["surface": "mac", "app": String((NSRunningApplication(processIdentifier: info.pid)?.localizedName ?? info.app).prefix(200)),
                               "window": Int(info.id), "bundle": HandsWindows.bundleID(info.pid)]
                }
            }
        }
        let observed = stateLock.withLock { bound.flatMap { observations[$0.id]?.matching($0) } }
        if steps.contains(where: { $0.string("space") == "image" }) {
            binding["image_id"] = observed?.picture?.id ?? "none"
        }
        // Reading the window for every step stays well inside the hub's wait: past this, later steps say late.
        let readUntil = Date().addingTimeInterval(4)
        let previews: [JSONObject] = steps.enumerated().map { index, step in
            let verb = step.string("do")
            if verb == "open" { return ["i": index + 1, "resolved": "now", "tier": openTier(step)] }
            guard Date() < readUntil else { return ["i": index + 1, "resolved": "late", "tier": "unknown"] }
            if verb == "menu" {
                var entry: JSONObject = ["i": index + 1, "resolved": "late", "tier": "submit",
                                         "name": HandsAX.cap(HandsApplicationMenu.title(step))]
                if let bound, !steps.prefix(index).contains(where: { $0.string("do") == "open" }) {
                    switch Self.onOwner(bound.pid, { HandsApplicationMenu.item(pid: bound.pid, step: step) }) {
                    case .success:
                        entry["resolved"] = "now"
                        entry["tier"] = menuTier(step, in: bound)
                    case .failure(let failure):
                        if failure.code == "not_found" { entry["missing"] = true }
                    }
                }
                return entry
            }
            if Self.pointerVerbs.contains(verb) {
                // The same reading of what is under each point as the run makes before it presses: a point on
                // Delete in an open context menu asks first here too, and so does one that cannot be read.
                guard let bound else { return ["i": index + 1, "resolved": "late", "tier": "unknown"] }
                var entry: JSONObject = ["i": index + 1, "resolved": "now", "tier": HandsRules.verbTiers[verb] ?? "write"]
                if Self.opensMenu(step, nil) { entry["opens"] = true }
                if let control = pointerRead(step, bound: bound, bringForward: false, captured: .some(observed?.picture?.map)).submit {
                    entry["tier"] = "submit"
                    if !control.isEmpty { entry["name"] = String(control.prefix(200)) }
                }
                return entry
            }
            guard let bound, let target = step["target"] as? JSONObject else {
                return ["i": index + 1, "resolved": "late", "tier": "unknown"]
            }
            switch resolve(target, in: bound, includeOffscreen: searchesOffscreen(step, in: bound)) {
            case .node(let node, _):
                var entry: JSONObject = ["i": index + 1, "resolved": "late", "tier": tier(step, node)]
                if node.secure, entry.string("tier") == "blocked" { entry["reason"] = "secure_field" }
                // A ref is pinned now; a {role, name} or {text} target is still found again when its step runs.
                if let ref = target["ref"] as? String {
                    entry["resolved"] = "now"
                    entry["ref"] = ref
                    entry["fingerprint"] = String(node.fingerprint.prefix(200))
                }
                if !node.role.isEmpty { entry["role"] = node.role }
                if !node.name.isEmpty { entry["name"] = String(node.name.prefix(200)) }
                // A step that opens a menu, popover or page may bring a later step's missing target with it.
                if Self.opensMenu(step, node) || (verb == "press" && ["link", "menubutton"].contains(node.role)) { entry["opens"] = true }
                return entry
            case .failed(let reason, _):
                var entry: JSONObject = ["i": index + 1, "resolved": "late", "tier": "unknown"]
                // Nothing there now: said, so a needs_decision is never mistaken for a control that exists.
                if ["not_found", "stale_ref", "unknown_ref"].contains(reason) { entry["missing"] = true }
                return entry
            }
        }
        var classified = previews
        var seen = Set<String>()
        func appApproval(_ app: String, _ bundle: String, opened: Bool, at i: Int) {
            guard needsAllow(app, bundle: bundle, opened: opened, preview: true), seen.insert(bundle).inserted else { return }
            let why = HandsGuard.askFirst(bundle: bundle) ? HandsGuard.askFirstWhy(app: app, bundle: bundle)
                : "\(app) is on the Hands ask-first list."
            classified[i]["app_approval"] = HandsAX.cap(why)
        }
        if !steps.isEmpty, let bundle = binding["bundle"] as? String {
            appApproval(binding.string("app"), bundle, opened: false, at: 0)
            if let bound, let size = windowFrame(bound)?.size {
                binding["width"] = Int(size.width.rounded())
                binding["height"] = Int(size.height.rounded())
            }
        }
        for (i, step) in steps.enumerated() where step.string("do") == "open" {
            if let found = (step["app"] as? String).flatMap({ opener.find($0) })
                ?? (step["url"] as? String).flatMap({ URL(string: $0) }).flatMap({ opener.handler($0) }) {
                appApproval(found.name, found.bundle, opened: true, at: i)
            }
        }
        return ["generation": observed?.generation ?? 0, "binding": binding, "steps": classified]
    }

    /// An app Foveo may never open is blocked at preview, before anyone is asked anything.
    private func openTier(_ step: JSONObject) -> String {
        guard let query = step["app"] as? String else { return HandsRules.verbTiers["open"] ?? "navigate" }
        guard let found = opener.find(query) else { return "navigate" }
        if HandsGuard.stop(app: found.bundle) != nil || deniedApp(found, query: query) { return "blocked" }
        return HandsRules.verbTiers["open"] ?? "navigate"
    }

    private func deniedApp(_ found: HandsApps.Found, query: String) -> Bool {
        let deny = policy["deny_apps"] as? [String] ?? []
        return [found.name, found.bundle, query].contains { HandsRules.appMatches($0, deny) }
    }

    // MARK: Run

    struct Outcome {
        var status = "ok"
        var effect: String?
        var stop: String?
        var detail: String?
        var interrupted = false
        var blockedByMenu = false
        var updatingAddress: AXUIElement?
        /// What Foveo read that confirms the step (with effect confirmed).
        var evidence: String?
        /// What the observation can prove, independently of successful dispatch.
        var verification: String?
        /// What a pointer step landed on: role, name and ref.
        var hit: JSONObject?
        /// The element the step left keyboard focus in (fill, type, focus), for the next untargeted key.
        var focus: AXUIElement?

        /// Confirmed with what proves it, or the fallback effect when nothing readable changed.
        static func read(_ evidence: String?, otherwise: String = "sent", interrupted: Bool = false) -> Outcome {
            Outcome(effect: evidence == nil ? otherwise : "confirmed", interrupted: interrupted, evidence: evidence)
        }
    }

    private static let reasonText: [String: String] = [
        "ambiguous_target": "Two or more controls match that target. Use one of these refs:",
        "stale_ref": "That ref is gone or changed since the look. Fresh refs:",
        "unknown_ref": "No look gave that ref. Use a ref from the latest look. Fresh refs:",
        "not_found": "Nothing in the window matches that target. Fresh refs:",
        "window_closed": "The window closed.",
        "app_not_responding": "The app did not answer. Wait for it to respond, then look at the same window and check for any changes before continuing.",
        "not_visible": "The item is still outside the visible area or its position cannot be verified. Scroll the containing list and look again.",
        "dialog": "A dialog or sheet opened. The person can answer it; look again afterwards.",
        "secure_field": "This field may hold a password, payment detail or verification code. Foveo leaves it to the person.",
        "secure_input": "Secure typing is on (a password prompt is open). Foveo hands it to the person and never types there.",
        "system_security": "Hands never acts on the login window, security prompts or privacy settings.",
        "foveo_ui": "That target is part of Foveo itself.",
        "browser_window": "Chrome windows are driven by Foveo for Chrome. Use a tab: target.",
        "needs_accessibility": "That control ignores Accessibility and Foveo cannot use the pointer here. Ask the person to click it.",
        "expect_failed": "A check after the step failed. Fresh refs:",
        "assert_failed": "The check did not hold. Fresh refs:",
        "wait_timeout": "The wait ran out. Fresh refs:",
        "noop": "Nothing changed after that step. Fresh refs:",
        "disabled": "The control is disabled. Fresh refs:",
        "not_editable": "That target does not take text. Fresh refs:",
        "not_toggle": "That target is not a checkbox or switch. Fresh refs:",
        "not_supported": "Foveo cannot do that here. Fresh refs:",
        "off_display": "That point is off every display (the window runs off the screen there), so Foveo did not use the pointer. Choose a point that shows, or ask the person to move the window.",
        "step_failed": "The step did not work. Fresh refs:",
        "denied": "The step was not allowed.",
        "window_resized": "The window changed size. Look again and plan new coordinates before continuing.",
        "timeout": "Approval expired. The requested action did not run.",
        "pause_timeout": "The plan stayed paused too long and was stopped.",
        "accessibility_revoked": "Accessibility permission was turned off, so Hands stopped.",
        "input_during_approval": "There was other input before the approved action could run. The action was not sent.",
        "approval_focus_changed": "The foreground window changed while the question was open. Hands left it alone. The approved action was not sent.",
        "approval_resume_failed": "Hands could not get back to the exact work window after Allow. The approved action was not sent.",
        "app_declined": "The person did not allow Foveo to use this app.",
        "no_window": "That step needs a window. Open an app first, or pass a window: target from hands_status.",
        "window_parked": "The window is still tucked away. Check the desktop limit and open dialogs, or ask the person to use Show.",
        "other_space": "Hands parked this window on another Space. Use Show to bring it back before reading it.",
        "app_hidden": "The app is hidden. Show the app before looking at this window.",
        "window_not_visible": "The window is not visible. It may be minimized, on another Space or still switching. Check hands_status before continuing.",
        "password_manager": "Hands never drives a password manager or Keychain Access. The person uses it.",
        "app_not_found": "Check the name in hands_status, or use the app's bundle id.",
        "denied_app": "This app is on the Hands deny list.",
        "blocked_url": "Hands opens http and https addresses only, and never a browser's own pages.",
        "live_input_off": "This copy of Foveo never opens apps or uses the pointer (tests and Foveo Dev).",
        "out_of_bounds": "That point is outside the window. Use 0 to 1 with space normalized, or points inside the window with space window.",
        "occluded": "Something else covers that point (another window, or Foveo's pill). Move it, or choose a point that shows.",
        "window_hidden": "The window did not come to the front, so Foveo did not use the pointer.",
        "fill_unverified": "Foveo could not verify the complete value. Check it before continuing. Fresh refs:",
        "target_changed": "The target moved, changed or disappeared before the action. Look again and check its current position. Fresh refs:",
        "focus_elsewhere": "Check the intended window and field before continuing. Do not retry an edit until you have checked its result. Fresh refs:",
        "would_replace_selection": "Text the plan did not select is selected there, and that key would replace it, so Foveo did not press it. Fresh refs:",
        "removed_text": "That key took text away it was not meant to, so Foveo stopped. Undo may bring it back. Fresh refs:",
    ]

    /// A step under way, for the bar: "Filling "Name" · 3/7", with brackets on the control.
    private func acting(_ intent: String, _ step: String, _ n: Int?, of count: Int, target: CGRect? = nil, ripple: Bool = false,
                        note: String? = nil, change: String? = nil) {
        report(.acting(HandsActing(intent: intent, step: step, progress: n.map { "\($0)/\(count)" }, target: target, ripple: ripple, note: note, change: change),
                       agent: nil))
    }

    private func label(_ step: JSONObject, _ name: String?) -> String {
        let quoted = (name ?? HandsRules.targetLabel(step)).isEmpty ? "" : " \"\(HandsAX.clean(name ?? HandsRules.targetLabel(step), 40))\""
        switch step.string("do") {
        case "press": return "Clicking\(quoted)"
        case "fill": return "Filling\(quoted)"
        case "type": return "Typing\(quoted.isEmpty ? "" : " in\(quoted)")"
        case "key": return "Pressing \(HandsRules.chord(step.string("key")))"
        case "select": return "Choosing \"\(HandsAX.clean(step.string("option"), 40))\""
        case "toggle": return "Turning\(quoted) \((step["on"] as? Bool ?? true) ? "on" : "off")"
        case "menu": return "Choosing \(HandsApplicationMenu.title(step))"
        case "scroll": return "Scrolling"
        case "hover": return "Pointing at\(quoted)"
        case "focus": return "Focusing\(quoted)"
        case "wait": return "Waiting"
        case "assert": return "Checking"
        case "open": return step["app"] != nil ? "Opening \(HandsAX.clean(name ?? step.string("app"), 40))" : "Opening \(URL(string: step.string("url"))?.host ?? "a page")"
        case "click_at": return step["button"] as? String == "right" ? "Right-clicking a point" : (step["clicks"] as? Int == 2 ? "Double-clicking a point" : "Clicking a point")
        case "drag": return "Dragging"
        case "stroke": return "Drawing a stroke"
        default: return step.string("do").capitalized
        }
    }

    static let quitReason = "Quitting closes all windows in this app. Check for unsaved work in other windows first."

    private static func quitsApp(_ step: JSONObject) -> Bool {
        if step.string("do") == "key" { return HandsRules.chord(step.string("key")) == "Meta+q" }
        guard step.string("do") == "menu", let path = step["path"] as? [String], path.count == 2 else { return false }
        return path[1] == "Quit " + path[0]
    }

    /// What a question in the pill is about, as a short phrase: "press Enter in Notes".
    private func askWhat(_ step: JSONObject, _ name: String?, app: String) -> String {
        if Self.pointerVerbs.contains(step.string("do")) {
            let what = (name ?? "").isEmpty ? "a control" : "\"\(HandsAX.clean(name ?? "", 40))\""
            if step.string("do") == "drag" {
                func endpoint(_ key: String) -> String {
                    if let (x, y) = HandsPointer.coordinates(step[key]) {
                        return String(format: "(%.2f, %.2f)", x, y)
                    }
                    guard let target = step[key] as? JSONObject else { return "unknown" }
                    return HandsAX.clean((target["name"] ?? target["text"] ?? target["ref"]) as? String ?? "control", 35)
                }
                let space = step["space"] as? String ?? "normalized"
                return "drag from \(endpoint("from")) to \(endpoint("to")) in \(HandsAX.clean(app, 40)) (\(space))"
            }
            if step.string("do") == "stroke" { return "draw a stroke in \(app)" }
            return "press \(what) in \(app)"
        }
        if Self.quitsApp(step) { return "quit \(HandsAX.clean(app, 60))" }
        if step.string("do") == "menu" { return "choose \(HandsApplicationMenu.title(step)) in \(HandsAX.clean(app, 60))" }
        let what = label(step, name).replacingOccurrences(of: "Clicking", with: "press").replacingOccurrences(of: "Pressing", with: "press")
        return "\(what.prefix(1).lowercased() + what.dropFirst()) in \(app)"
    }

    /// Why a step asks first, in one sentence. `returnWhy`: what a Return key would do here, if it sends.
    private func askWhy(_ step: JSONObject, _ node: HandsNode?, pointerSubmit: String?, returnWhy: String?, hubAsked: Bool) -> String {
        if Self.quitsApp(step) { return Self.quitReason }
        if step.string("do") == "menu" { return "Menu commands can change this document or the whole app. Check the command before allowing it." }
        if let returnWhy { return returnWhy }
        if step.string("do") == "key" {
            let chord = HandsRules.chord(step.string("key"))
            if chord == HandsRules.chord("Meta+Shift+q") { return "This shortcut can log you out and close all your apps." }
            if chord.hasSuffix("+Delete") || chord.hasSuffix("+Backspace") { return "This shortcut can delete selected items. Check the selection first." }
            if chord.hasSuffix("+Enter") && HandsRules.isSubmitChord(chord) { return "This shortcut can send or submit work. Check the destination first." }
        }
        if pointerSubmit == "" { return "Foveo could not verify what is at this point. Check it before allowing." }
        if pointerSubmit != nil { return "This point may send, pay or delete. Check the target before allowing it." }
        if tier(step, node) == "submit" {
            if step.string("do") == "select" {
                return "This choice may send, pay or delete. Check the option before allowing it."
            }
            let name = node?.name ?? HandsRules.targetLabel(step)
            return "It would press \(name.isEmpty ? "a control" : "\"\(HandsAX.clean(name, 40))\""), and sending, paying or deleting asks first."
        }
        return hubAsked ? "This step needs approval under the current Hands rules." : "Sending, paying or deleting asks first."
    }

    /// Sleeps in short slices; false the moment the gate leaves running.
    private func dwell(_ seconds: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            guard gate.isRunning else { return false }
            Thread.sleep(forTimeInterval: min(0.015, end.timeIntervalSinceNow))
        }
        return gate.isRunning
    }

    private func nextDeadline() -> Date {
        defer { handoffDeadline = nil }
        let deadline = Date().addingTimeInterval(decisionTimeout)
        return min(handoffDeadline ?? deadline, deadline)
    }

    private func requestDecision(planId: String, step: Int, verb: String, about: JSONObject = [:], deadline: Date) -> String {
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

    private func pillAnswer(planId: String, step: Int, deadline: Date) -> String {
        let answer = mailbox.waitAnswer(until: deadline, gate: gate)
        gate.answered()
        if scopedQuestions {
            let outcome = gate.isStopped ? "cancelled" : answer == "deny" ? "skip" : answer
            sink?.event(["kind": "step.answered", "plan_id": planId, "step": step, "outcome": outcome])
        }
        return answer == "deny" ? "skip" : answer
    }

    private func run(_ command: JSONObject) throws -> JSONObject {
        let planId = command.string("plan_id")
        let plan = command["plan"] as? JSONObject ?? [:]
        let steps = plan["steps"] as? [JSONObject] ?? []
        let ask = Set(command["ask"] as? [Int] ?? [])
        let approval = command.string("approval")
        let intent = plan.string("intent")
        let pace = Self.pace(person: personPace(), plan: plan["pace"] as? String)
        var results: [JSONObject] = steps.indices.map { ["i": $0 + 1, "status": "not_run"] }
        func finish(_ status: String, _ reason: String? = nil, context: String? = nil) -> JSONObject {
            var out: JSONObject = ["status": status, "steps": results, "returned": false,
                                   "return_reason": "The plan stopped before it could check the starting window."]
            if let reason, !reason.isEmpty { out["reason"] = String(reason.prefix(64)) }
            if let context, !context.isEmpty { out["context"] = String((context + "\n\n" + HandsRules.note).prefix(16000)) }
            return out
        }

        // The gate first, with any Stop or Pause that arrived early, so nothing comes forward after a Stop.
        mailbox.reset()
        scopedQuestions = command["decision_timeout_ms"] != nil
        decisionTimeout = Double(command["decision_timeout_ms"] as? Int ?? 120_000) / 1000
        handoffDeadline = (command["decision_deadline_ms"] as? Int).map { Date(timeIntervalSince1970: Double($0) / 1000) }
        let admitted = stateLock.withLock { () -> [CGWindowID: Observation]? in
            guard !handingBack else { return nil }
            gate.begin()
            if holdNext.value == 1 { gate.pauseByYou(.pill) }
            current = planId
            planEnds = ends
            decidedApps.removeAll()
            runApproval = approval
            return observations
        }
        guard let observed = admitted else { return finish("stopped_by_user", "paused_by_user", context: "Wait for the person to Resume or End.") }
        defer {
            stateLock.withLock {
                gate.end()
                current = nil
                stepImageMap = nil
                stepSelection = nil
            }
        }
        report(.touch(agent: command["agent"] as? String))
        let early = stateLock.withLock { earlyStop.removeValue(forKey: planId) }
        if early == "stop" { gate.stop(byYou: false, .agent) } else if early == "pause" { gate.pauseByAgent() }
        let initialPauses = gate.observe().pauses
        var cursor = 0
        var stop: (status: String, reason: String, detail: String?, candidates: [String])?
        var blockedByMenu = false
        var pausedAt: Date?
        /// While paused: the pill offers Resume (said once), for at most nine minutes, then carrying on. False when
        /// the pause ran out and stopped the plan.
        func holdWhilePaused() -> Bool {
            while gate.isPaused {
                if pausedAt == nil {
                    pausedAt = Date()
                    paused(byYou: gate.current == .pausedByYou)
                }
                Thread.sleep(forTimeInterval: 0.03)
                if let since = pausedAt, Date().timeIntervalSince(since) > 9 * 60 {
                    gate.stop(byYou: false, .agent)
                    stop = ("stopped", "pause_timeout", nil, [])
                    return false
                }
            }
            if pausedAt != nil {
                pausedAt = nil
                if gate.isRunning, cursor < steps.count { acting(intent, "Carrying on", cursor + 1, of: steps.count) }
            }
            return true
        }

        // A held plan waits even before binding. Bringing forward a tucked app is itself a visible action.
        guard holdWhilePaused(), !gate.isStopped else {
            let status = gate.current == .stoppedByYou ? "stopped_by_user" : "stopped"
            report(.planEnded(status: status, text: "Stopped", handback: false))
            return finish(status, stop?.reason ?? status, context: "Stopped. Nothing ran.")
        }

        // A plan on "mac" starts with no window; its open binds one. Any other plan binds now, bringing a
        // window on another Space forward first (never once a Stop or Pause has landed).
        let tapOn = liveInput && takeover.start()
        if liveInput, !tapOn { Log.app.notice("hands.tap.unavailable") }
        let initialInput = gate.inputStamp
        let initialWindow = captureOrigin()
        var attemptedSwitch = false
        let firstAction = steps.firstIndex { !["wait", "assert"].contains($0.string("do")) }
        let needsKeyboard = steps.prefix { $0.string("do") != "open" }.contains { Self.typing.contains($0.string("do")) }
        var handback = false
        stateLock.withLock {
            if ends == planEnds {
                sessionWork = nil
                mayReturn = (tapOn || labWindowFocus) && !gate.recentInput && gate.inputStamp == initialInput
            }
        }
        defer { takeover.stop() }

        // All reads (including proof) finish in the work window. Verify the
        // actual foreground window before sending the result to either hub.
        func complete(_ reply: JSONObject) -> JSONObject {
            var out = reply
            let safe = !handback && gate.isRunning && gate.observe().pauses == initialPauses &&
                gate.inputStamp == initialInput && !gate.recentInput
            let (origin, work, permitted) = stateLock.withLock { () -> (ReturnWindow?, ReturnWindow?, Bool) in
                guard ends == planEnds else { return (nil, nil, false) }
                mayReturn = mayReturn && safe
                return (sessionBackTo, sessionWork, mayReturn)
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
        var bound: Bound?
        let usesPicture = steps.contains { $0.string("space") == "image" }
        if !Self.startsUnbound(plan) {
            do {
                // A hidden window has no current geometry to check. Never unpark
                // or switch Spaces to investigate a stale picture.
                let keyboardOnly = steps.allSatisfy { ["type", "key"].contains($0.string("do")) && $0["target"] == nil }
                bound = try bind(plan["target"] as? String, bringForward: !usesPicture, keyboardOnly: keyboardOnly,
                                 allowed: { [gate] in gate.isRunning })
            }
            catch let failure as Failure {
                let status = ["foveo_ui", "system_security", "browser_window", "password_manager"].contains(failure.code) ? "denied" : "error"
                return complete(finish(status, failure.code, context: Self.reasonText[failure.code]))
            }
        }
        // The hub approved one window (or none). Never run anywhere else.
        if let approved = command["binding"] as? JSONObject {
            let window = approved["window"] as? Int
            if window != bound.map({ Int($0.id) }) { return complete(finish("error", "window_changed")) }
        }
        let startWindow = bound?.id
        let approved = command["binding"] as? JSONObject
        var approvedSize: CGSize?
        if let w = approved?["width"] as? Int, let h = approved?["height"] as? Int { approvedSize = CGSize(width: w, height: h) }
        // Freeze at admission, never refresh a running plan from a later look.
        let initial = bound.flatMap { observed[$0.id]?.matching($0) }
        // Freeze the exact sheet and field the last look addressed. An unexpected
        // dialog appearing during the plan never becomes a keyboard destination.
        // If that sheet disappeared or stopped responding, do not redirect
        // untargeted input into the document. A fresh semantic look can rebind.
        bound?.panel = initial?.panel
        var layout = bound.flatMap { initial?.size ?? approvedSize ?? windowFrame($0)?.size }
        var planImage = initial?.picture?.map
        func resized(_ window: Bound) -> Bool {
            guard let size = windowFrame(window)?.size else { return true }
            return size != layout || (approvedSize != nil && size != approvedSize)
        }

        // Validate every picture point before the first edit, including stroke
        // interiors. Recheck geometry again at dispatch and after approvals.
        var opened = false
        for (index, step) in steps.enumerated() {
            if step.string("do") == "open" { opened = true }
            guard step.string("space") == "image" else { continue }
            let reason: String
            let detail: String
            if opened || planImage == nil || (approved?["image_id"] != nil && approved?.string("image_id") != initial?.picture?.id) {
                reason = "not_supported"
                detail = "Get a fresh look or proof picture of this window before pointing at pixels."
            } else if let bound, !resized(bound), let frame = windowFrame(bound) {
                if Self.imagePoints(step).allSatisfy({ x, y in
                    mapPoint(x, y, space: "image", bound: bound, frame: frame, captured: .some(planImage)) != nil
                }) { continue }
                reason = "out_of_bounds"
                detail = "A point is outside the picture."
            } else {
                reason = "window_resized"
                detail = "The window size changed. Look again before pointing."
            }
            results[index] = ["i": index + 1, "status": "failed", "reason": reason]
            stop = ("stopped", reason, detail + " Nothing ran.", [])
            break
        }

        if stop == nil, let bound {
            noteUse(bound)
            // Avoid a tiler reflow during pointer work.
            if gate.isRunning, !steps.contains(where: Self.usesCoordinates) { tidyDesktop(keep: bound) }
        }
        let hotkey = liveInput
        if hotkey { DispatchQueue.main.async { HandsStopHotKey.register { [weak self] in self?.hotkeyStop() } } }
        defer {
            if hotkey { DispatchQueue.main.async { HandsStopHotKey.unregister() } }
        }
        var settle = bound.map { HandsSettle(pid: $0.pid) }
        if !gate.isPaused { acting(intent, "Getting ready", 1, of: steps.count) }
        let before = plan.string("finish") == "diff" ? bound.map { outline($0, maxChars: 6000).text } ?? "" : ""

        /// Where the plan stopped, for a compact failure context: the control, the ref it named, and what was near.
        var stopNode: HandsNode?
        var stopRef: String?
        var stopNear = [JSONObject]()
        /// What the person (or the decider) already allowed, by step: a Pause before that step ran never asks
        /// again about the same action, but a step that now resolves to something else asks afresh.
        struct Grant: Equatable {
            let action: String
            let element: HandsRefs.AXElementKey?
        }
        var allowed = [Int: (grant: Grant, input: Int64, page: ApprovalPage?)]()
        var appInput = [Int: Int64]()
        /// Steps whose effect Foveo could not confirm (unverified or sent), shown with the next question asked.
        var unverified = [Int]()
        /// Where the plan last left keyboard focus (fill, type, focus, key), and a selection it made itself.
        var focusIntent: AXUIElement?
        var destinations = [Int: KeyboardDestination]()
        var calculations = [Int: (input: String, display: [String])]()
        var waitingForEditor = false
        var returnRow: AXUIElement?
        var finderSelection: FinderItem?
        var planSelection: SelectionMark?
        /// Menus the plan's own steps opened, by step; the last step that opened one; and, by step, the item a
        /// menu choice approved the step before.
        var menuOpenedBy = [Int: AXUIElement]()
        var menuOpener: MenuOpener?
        var menuChosen = [Int: String]()
        /// A step closed the plan's window on purpose: later steps need an open or another target.
        var closedWindow = false
        if let bound { menuWatch.watch(bound.pid) }
        defer {
            if let bound { rememberMenuOwner(bound) }
            menuWatch.stop()
        }

        while stop == nil, cursor < steps.count {
            guard holdWhilePaused() else { break }
            if gate.isStopped { break }
            let index = cursor
            let n = index + 1
            let step = steps[index]
            let verb = step.string("do")
            stateLock.withLock {
                stepImageMap = nil
                stepSelection = planSelection
            }

            if var current = bound {
                // The binding is re-checked before every step.
                let window = current.window, id = current.id
                let title: String?? = Self.onOwner(current.pid) {
                    HandsAX.string(window, kAXRoleAttribute) == nil || HandsAX.windowID(window) != id ? nil : .some(HandsAX.string(window, kAXTitleAttribute))
                }
                guard let title else {
                    let closed = HandsWindows.presence(id, pid: current.pid) == false
                    if closed { desktop.tombstone(id) }
                    let reason = closed ? "window_closed" : "app_not_responding"
                    results[index] = ["i": n, "status": "failed", "reason": reason]
                    stop = ("error", reason, nil, [])
                    break
                }
                current.title = title ?? current.title
                bound = current
                if let hard = HandsGuard.stop(pid: current.pid, window: current.id, title: current.title, chromeHands: chromeHands) {
                    stop = ("denied", hard.rawValue, nil, [])
                    break
                }
            } else if Self.needsWindow(step) {
                results[index] = ["i": n, "status": "failed"]
                stop = ("stopped", "no_window", nil, [])
                break
            }
            // Ask-first apps (terminals, System Settings, messaging and mail): before any step
            // uses the window, also after a Pause or an open that moved the plan. Allowed once, asked never again.
            if let current = bound {
                switch allowApp(current.app, bundle: current.bundle, planId: planId, step: n, verb: verb, intent: intent,
                                opened: current.id != startWindow, unverified: unverified) {
                case .allowed: break
                case .granted(let stamp): appInput[n] = appInput[n] ?? stamp
                case .paused: continue
                case .refused(let status, let reason):
                    stop = (status, reason, nil, [])
                }
                if stop != nil { break }
            }
            // A new plan may deliberately switch away from a different app.
            // Never chase focus after a pause, approval or human switch.
            // Reading first doesn't consume an explicit window switch. Do it
            // before the first edit, including a selection or a multiline fill.
            if index == firstAction, !attemptedSwitch, let bound,
               ["key", "type", "menu", "focus"].contains(verb)
                || (plan.string("target") == "window:\(bound.id)" && needsKeyboard)
                || (Self.webBrowsers.contains(bound.bundle) && (verb == "select" || Self.pagesDocument(step))),
               bound.panel == nil, !hasFinderEditor(bound),
               let source = initialWindow, !source.same(as: ReturnWindow(bound)),
               source.pid == bound.pid || plan.string("target") == "window:\(bound.id)",
               !isFront(ReturnWindow(bound)) {
                // A window number shared by two different AX objects is
                // not permission to switch between them.
                if source.pid == bound.pid, source.id == bound.id {
                    stop = ("stopped", "focus_elsewhere",
                            "The focused window and the listed window have different identities. Nothing was sent.", [])
                    break
                }
                attemptedSwitch = true
                guard (tapOn || labWindowFocus), transfer(from: source, to: ReturnWindow(bound), allowed: {
                    self.gate.isRunning && self.gate.observe().pauses == initialPauses &&
                    self.gate.inputStamp == initialInput && !self.gate.recentInput &&
                    self.stateLock.withLock { self.planEnds == self.ends }
                }) else {
                    stop = ("stopped", "focus_elsewhere",
                            focusFailure(bound, "The starting window changed or the switch could not be verified. No input was sent.").detail, [])
                    break
                }
            }
            if Self.typing.contains(verb) || verb == "fill" || verb == "menu", HandsGuard.secureInputOn {
                stop = ("stopped", "secure_input", nil, [])
                handback = true
                break
            }

            // open: every check before anyone is asked anything, and before anything opens.
            var opening: HandsApps.Found?
            if verb == "open" {
                if let query = step["app"] as? String {
                    guard let found = opener.find(query) else {
                        results[index] = ["i": n, "status": "failed"]
                        stop = ("stopped", "app_not_found", "No app called \"\(HandsAX.clean(query, 60))\" on this Mac.", [])
                        break
                    }
                    if let hard = HandsGuard.stop(app: found.bundle) {
                        stop = ("denied", hard.rawValue, nil, [])
                        break
                    }
                    if deniedApp(found, query: query) {
                        stop = ("denied", "denied_app", nil, [])
                        break
                    }
                    opening = found
                } else {
                    guard Self.openable(step.string("url")), let url = URL(string: step.string("url")) else {
                        stop = ("denied", "blocked_url", nil, [])
                        break
                    }
                    // The browser that would open it answers to the same rules as an app the plan names.
                    guard let browser = opener.handler(url) else {
                        results[index] = ["i": n, "status": "failed"]
                        stop = ("stopped", "app_not_found", "No app on this Mac opens web addresses.", [])
                        break
                    }
                    if let hard = HandsGuard.stop(app: browser.bundle) {
                        stop = ("denied", hard.rawValue, nil, [])
                        break
                    }
                    if deniedApp(browser, query: browser.name) {
                        stop = ("denied", "denied_app", nil, [])
                        break
                    }
                    opening = browser
                }
                if let opening {
                    switch allowApp(opening.name, bundle: opening.bundle, planId: planId, step: n, verb: verb, intent: intent, unverified: unverified) {
                    case .allowed: break
                    case .granted(let stamp): appInput[n] = appInput[n] ?? stamp
                    case .paused: continue
                    case .refused(let status, let reason):
                        stop = (status, reason, nil, [])
                    }
                    if stop != nil { break }
                }
            }

            // Resolve the target now, at the moment the step runs.
            var node: HandsNode?
            var name: String?
            var refNow: String?
            if verb == "menu", let bound {
                switch Self.onOwner(bound.pid, { HandsApplicationMenu.item(pid: bound.pid, step: step) }) {
                case .success(let item): node = item; name = item.name
                case .failure(let failure):
                    results[index] = ["i": n, "status": "failed", "reason": failure.code]
                    stop = ("stopped", failure.code, "Check the exact, enabled menu path with hands_look and menu_path.", [])
                }
                if stop != nil { break }
            }
            if let bound, let target = step["target"] as? JSONObject {
                switch resolve(target, in: bound, includeOffscreen: searchesOffscreen(step, in: bound)) {
                case .failed(let reason, let candidates):
                    var entry: JSONObject = ["i": n, "status": "failed", "reason": reason]
                    var detail: String?
                    if reason == "not_found" {
                        let miss = Self.onOwner(bound.pid) { nearNow(target, in: bound) }
                        if let wanted = miss.wanted { entry["wanted"] = wanted }
                        if !miss.near.isEmpty { entry["near"] = miss.near }
                        stopNear = miss.near
                    } else if reason == "stale_ref", let ref = target["ref"] as? String {
                        detail = Self.onOwner(bound.pid) { renamedNow(ref, in: bound) }
                        stopRef = ref
                    }
                    results[index] = entry
                    stop = ("stopped", reason, detail, candidates)
                case .node(let found, let ref):
                    node = found
                    name = found.name
                    if let named = target["ref"] as? String, ref != named { refNow = ref }
                }
                if stop != nil { break }
                if node?.secure == true, Self.typing.contains(verb) || verb == "focus" {
                    stop = ("stopped", "secure_field", nil, [])
                    handback = true
                    break
                }
            }
            // A point can land on Send or Pay as surely as a ref can: the control under it is classified too.
            var pointerAt: PointerRead?
            if Self.pointerVerbs.contains(verb), let bound {
                if Self.usesCoordinates(step), resized(bound) {
                    results[index] = ["i": n, "status": "failed", "reason": "window_resized"]
                    stop = ("stopped", "window_resized", nil, [])
                    break
                }
                // One picture's map for the whole step: read, any recheck after an Allow, and the gesture itself.
                let captured = stateLock.withLock { () -> HandsShot.ImageMap?? in
                    stepImageMap = .some(planImage)
                    return stepImageMap
                }
                let read = pointerRead(step, bound: bound, bringForward: true, captured: captured)
                pointerAt = read
                pointerFrame = read.frame
                pointerSignature = read.signature
                if let control = read.submit {
                    name = control
                }
            }
            if let bound, verb == "key" || verb == "type" || verb == "menu" {
                gate.backgroundWork(in: nil)
                if gate.recentInput, gate.pauseByYou(.key) { continue }
                guard gate.isRunning else { continue }
                let issue: Outcome? = Self.onOwner(bound.pid) {
                    if let input = HandsCalculator.input(step, in: bound) {
                        guard focusIntent == nil, let pad = initialKeypad(bound) else {
                            return focusFailure(bound, "Check the Calculator window and its keypad before continuing.")
                        }
                        // Reject an unsupported suffix before the first press.
                        guard (1...32).contains(input.utf8.count), Set(input).allSatisfy({ pad.button($0, in: bound) != nil }) else {
                            return Outcome(status: "failed", stop: "not_supported",
                                           detail: "Use up to 32 digits or operations with matching Calculator buttons. Nothing was entered.")
                        }
                        if let previous = calculations[n], previous.display != pad.display {
                            return Outcome(status: "failed", stop: "target_changed")
                        }
                        calculations[n] = (input, pad.display)
                        return nil
                    }
                    guard let focused = keyboardFocus(bound, matching: node == nil || verb == "menu" ? focusIntent : nil,
                                                      afterReturn: waitingForEditor && gate.observe().pauses == initialPauses ? returnRow : nil) else {
                        if step.string("key") != "Escape", let menu = keyboardMenu(bound) { return menu }
                        return focusFailure(bound, "The keyboard destination changed before the step. Check which field is active.")
                    }
                    if verb == "menu", let node {
                        guard let editor = HandsAX.node(focused), !editor.secure, !HandsGuard.secureInputOn else {
                            return Outcome(status: "not_run", stop: "secure_field")
                        }
                        let range = Self.selectedRange(focused)
                        if let previous = destinations[n] {
                            guard CFEqual(previous.focused, focused), previous.range == range else { return focusFailure(bound) }
                            guard CFEqual(previous.target, node.element) else { return Outcome(status: "failed", stop: "target_changed") }
                        } else {
                            destinations[n] = KeyboardDestination(focused: focused, target: node.element, range: range)
                        }
                        return nil
                    }
                    let target = node?.element ?? focused
                    guard owns(target, in: bound) else { return focusFailure(bound) }
                    if HandsAX.node(target)?.secure == true { return Outcome(status: "not_run", stop: "secure_field") }
                    let selectAll = HandsKeys.selects(step.string("key")) && HandsKeys.split(step.string("key")).base.lowercased() == "a"
                    if (selectAll && waitingForEditor) || (verb == "type" && returnRow != nil)
                        || ((selectAll || verb == "type") && bound.bundle == "com.apple.finder") {
                        guard let role = HandsAX.node(target)?.role, ["textbox", "searchbox", "combobox"].contains(role) else {
                            return focusFailure(bound, "The editor is not ready. Check the focused field before selecting or typing.")
                        }
                    }
                    if let blocked = selectionGuard(step, element: target, selection: planSelection) {
                        return Outcome(status: "failed", stop: blocked.reason, detail: blocked.detail)
                    }
                    let range = Self.selectedRange(target)
                    let key = step.string("key")
                    let duplicate = bound.bundle == "com.apple.finder" && HandsRules.chord(key) == HandsRules.chord("Meta+d")
                    let row = key == "Enter" || duplicate ? Self.selectedRow(target) : nil
                    var item: FinderItem?
                    if duplicate || (key == "Enter" && bound.bundle == "com.apple.finder" && HandsAX.node(target)?.role != "textbox") {
                        guard let row, let selected = finderSelection ?? FinderItem.read(row, in: bound),
                              selected.selected(in: bound), CFEqual(selected.row, row), CFEqual(selected.list, target) else {
                            return focusFailure(bound, "Select exactly one Finder item and check its name before continuing.")
                        }
                        item = selected
                    }
                    if let previous = destinations[n] {
                        guard previous.row == row else { return focusFailure(bound, "The selected item changed before Return.") }
                        guard CFEqual(previous.focused, focused), CFEqual(previous.target, target), previous.range == range else {
                            return focusFailure(bound, "The field or selection changed while the step was waiting.")
                        }
                    } else {
                        var destination = KeyboardDestination(focused: focused, target: target, range: range, row: row, item: item)
                        if let panel = bound.panel, panel.routesFolderKey(key) {
                            guard tapOn, HandsAX.focusedWindow(pid: bound.pid).map({ CFEqual($0, panel.location ?? panel.sheet) }) == true else {
                                return focusFailure(bound, "Check the active Save panel before navigating.")
                            }
                            var folder: String?
                            if panel.location != nil {
                                guard let path = Self.readBack(panel.field), !path.isEmpty else {
                                    return focusFailure(bound, "Check the path in Go to Folder before pressing Return.")
                                }
                                folder = path
                            }
                            destination.panelShortcut = (initialInput, initialPauses, folder)
                        }
                        destinations[n] = destination
                    }
                    return nil
                }
                if let issue, let reason = issue.stop {
                    blockedByMenu = issue.blockedByMenu
                    results[index] = ["i": n, "status": "failed", "reason": reason]
                    stop = ("stopped", reason, issue.detail, [])
                    handback = reason == "secure_field"
                    break
                }
            }
            // Return sends only where it lands on a composer or a Send default button: read that now.
            var returnWhy: String?
            if verb == "key", HandsRules.isSubmitKey(step.string("key")), let bound {
                returnWhy = Self.onOwner(bound.pid) {
                    HandsReturnContext.read(pid: bound.pid, window: bound.window, target: node?.element, bundle: bound.bundle).why
                }
            }
            // A step that opens a menu, followed by one that chooses Delete in it by name: ask now, before the menu
            // opens, about both. A menu closes while the pill asks, so asking at the item would find it gone.
            var menuChoice: String?
            if approval == "builtin", index + 1 < steps.count, Self.opensMenu(step, node) {
                let next = steps[index + 1]
                let label = HandsRules.targetLabel(next)
                if HandsRules.submitWordVerbs.contains(next.string("do")), let target = next["target"] as? JSONObject, target["ref"] == nil,
                   HandsRules.words(label).contains(where: HandsRules.submitWords.contains) {
                    menuChoice = label
                }
            }
            // The item a menu choice approved at the step before runs without asking again, but only if it is that
            // item, in the menu that step opened.
            var preApproved = false
            if let expected = menuChosen[n], let node, let bound, node.axRole == "AXMenuItem",
               HandsText.key(node.name).contains(HandsText.key(expected)), let menu = menuOpenedBy[n - 1] {
                preApproved = Self.onOwner(bound.pid) { HandsAX.isInside(node.element, menu) }
            }
            let resolvedTier = verb == "menu" ? bound.map { menuTier(step, in: $0) } ?? "submit" : tier(step, node)
            let lateSubmit = (node != nil && resolvedTier == "submit" || pointerAt?.submit != nil || returnWhy != nil) && !ask.contains(n) && !preApproved

            // Send, delete, pay: ask first, saying which step, what it would do and why.
            let asks = (ask.contains(n) || lateSubmit || menuChoice != nil) && !preApproved
            let appName = bound?.app ?? opening?.name ?? "this Mac"
            var what = asks ? askWhat(step, name, app: appName) : ""
            var why = asks ? askWhy(step, node, pointerSubmit: pointerAt?.submit, returnWhy: returnWhy, hubAsked: ask.contains(n)) : ""
            if let menuChoice, asks {
                what = "open the menu and choose \"\(HandsAX.clean(menuChoice, 40))\" in \(appName)"
                why = "This choice needs your permission. Foveo will open the menu only after you allow it."
            }
            let action = Self.approvalKey(what: what, why: why, fingerprint: node?.fingerprint ?? pointerAt.map { $0.signature.joined(separator: ",") },
                                          window: bound?.id)
            // Asked now (by the pill or a decider) and allowed: the step is checked again before it acts.
            var askedNow = false
            /// An item of an open menu Foveo closed itself to ask: on Allow, opened again and pressed by name.
            var closedMenuItem: String?
            let approvalTarget = node?.element ?? pointerAt?.hits.first?.node?.element ?? destinations[n]?.target
            let grant = Grant(action: action, element: approvalTarget.map { .init(element: $0) })
            if asks, allowed[n]?.grant != grant {
                let input = gate.inputStamp
                let page: ApprovalPage?
                if let bound, Self.webBrowsers.contains(bound.bundle) || isChromium(bound.pid), let approvalTarget,
                   pointerAt?.hits.first?.inMenu != true, node?.axRole != "AXMenuItem" {
                    page = Self.onOwner(bound.pid) {
                        ApprovalPage.read(approvalTarget, in: bound.window, verb: verb)
                    }
                } else {
                    page = nil
                }
                var about: JSONObject = ["what": HandsAX.cap(what), "why": HandsAX.cap(why)]
                if !unverified.isEmpty { about["unverified_before"] = unverified }
                let deadline = nextDeadline()
                let decision = approval == "builtin" || lateSubmit
                    ? requestDecision(planId: planId, step: n, verb: verb, about: about, deadline: deadline) : "ask_human"
                if gate.isStopped { break }
                if decision == "timeout" || decision == "deny" {
                    stop = ("denied", decision == "timeout" ? "timeout" : "denied", nil, [])
                    break
                }
                if decision != "ask_human" { askedNow = true }
                if decision == "ask_human" {
                    // A click on an item of an open menu: the menu would close while the pill asks. Foveo closes it
                    // itself and says so, and on Allow opens it again the way the plan did and presses that item.
                    var note = why
                    if verb == "click_at", let bound, let opener = menuOpener, let hit = pointerAt?.hits.first, hit.inMenu,
                       let menu = hit.menu, CFEqual(menu, opener.menu),
                       let item = hit.node, item.axRole == "AXMenuItem", !item.name.isEmpty {
                        closeMenu(menu, bound: bound)
                        closedMenuItem = item.name
                        note = "Foveo closed the menu to ask you. " + why
                    }
                    // Listening for the answer before anyone hears the question, so none is ever lost.
                    guard let focus = askForApproval() else { continue }
                    let question = mailbox.beginAsk()
                    var asking: JSONObject = ["kind": "step.asking", "plan_id": planId, "step": n, "do": verb]
                    if closedMenuItem != nil { asking["why"] = HandsAX.cap(note) }
                    sink?.event(asking.merging(about) { a, _ in a })
                    report(.asking(HandsAsking(intent: intent, what: what, why: why, headsUp: Self.headsUp(unverified), menuClosed: closedMenuItem != nil,
                                               progress: "\(n)/\(steps.count)", target: node?.frame.map(Self.cocoa),
                                               deadline: deadline, questionID: question)))
                    let answer = pillAnswer(planId: planId, step: n, deadline: deadline)
                    if answer == "timeout" { stop = ("denied", "timeout", nil, []); break }
                    if answer == "stop" || gate.isStopped {
                        if !gate.isStopped { gate.stop(byYou: true, .pill) }
                        stop = ("stopped_by_user", "stopped_by_user", nil, [])
                        break
                    }
                    if closedMenuItem != nil, answer == "paused" || gate.isPaused {
                        // The menu Foveo closed is not there to come back to after a pause.
                        results[index] = ["i": n, "status": "failed", "reason": "target_changed"]
                        stop = ("stopped", "target_changed", "Foveo closed the menu to ask, and the plan was paused before it could open it again.", [])
                        break
                    }
                    // Pause decides nothing. An answer received first remains
                    // valid for this exact control, subject to all the same
                    // focus, page and state checks before dispatch.
                    if answer == "paused" { continue }
                    if answer == "allow" {
                        if let reason = approvalFailure(focus, resume: bound != nil) {
                            results[index] = ["i": n, "status": "failed", "reason": reason]
                            stop = ("stopped", reason, nil, [])
                            break
                        }
                        askedNow = true
                    }
                    if answer == "skip" {
                        results[index] = ["i": n, "status": "not_run", "reason": "skipped_by_user"]
                        cursor += 1
                        acting(intent, "Skipped step \(n)", n, of: steps.count)
                        continue
                    }
                }
                if askedNow { allowed[n] = (grant, input, page) }
            }
            if let menuChoice, allowed[n]?.grant == grant { menuChosen[n + 1] = menuChoice }
            if closedMenuItem != nil, !gate.isRunning {
                results[index] = ["i": n, "status": "failed", "reason": "target_changed"]
                stop = ("stopped", "target_changed", "Foveo closed the menu to ask, and the plan was paused before it could open it again.", [])
                break
            }
            guard gate.isRunning else { continue }
            // After an Allow the step acts only on what was approved: found again now, it must be the same control,
            // or for a pointer step the same thing under every point in a window that has not moved.
            if let bound, Self.usesCoordinates(step), resized(bound) {
                results[index] = ["i": n, "status": "failed", "reason": "window_resized"]
                stop = ("stopped", "window_resized", nil, [])
                break
            }
            if askedNow, closedMenuItem == nil, let bound {
                var changed = false
                if Self.pointerVerbs.contains(verb) {
                    changed = pointerRead(step, bound: bound, bringForward: false, captured: stateLock.withLock { stepImageMap }).signature
                        != pointerAt?.signature
                } else if let target = step["target"] as? JSONObject {
                    switch resolve(target, in: bound, includeOffscreen: searchesOffscreen(step, in: bound)) {
                    case .node(let found, _):
                        changed = found.fingerprint != node?.fingerprint ||
                            (allowed[n]?.page?.permitsRedraw != true && node.map { !CFEqual($0.element, found.element) } == true)
                        if !changed { node = found }
                    case .failed: changed = true
                    }
                }
                if changed {
                    results[index] = ["i": n, "status": "failed", "reason": "target_changed"]
                    stop = ("stopped", "target_changed", "The approved control changed or was replaced. Nothing was sent.", [])
                    break
                }
            }

            // A scroll over what this step acts in is the person taking over; one in another app is not.
            if let bound {
                gate.setScrollZones(scrollZones(bound))
                let background = ["wait", "assert", "press", "toggle", "scroll", "fill"].contains(verb)
                gate.backgroundWork(in: background ? bound.pid : nil)
                // A background step can finish while the person works elsewhere. Do not follow it
                // with pointer, focus or keyboard work until they explicitly give the Mac back.
                if !background, gate.recentInput, gate.pauseByYou(.pointer) { continue }
            } else {
                gate.backgroundWork(in: nil)
                if verb == "open", gate.recentInput, gate.pauseByYou(.pointer) { continue }
            }
            sink?.event(["kind": "step.started", "plan_id": planId, "step": n, "do": verb])
            // A Stop or Pause may have landed while that was in flight: nothing is dispatched after it.
            guard gate.isRunning else { continue }
            let pointer = Self.pointerVerbs.contains(verb)
            let frame = node?.frame.map(Self.cocoa) ?? (pointer ? bound.flatMap(windowFrame).map(Self.cocoa) : nil)
            let description = label(step, name ?? opening?.name)
            let change = ["fill", "type", "open", "press", "toggle", "select", "menu"].contains(verb)
                || (verb == "key" && !["escape", "esc"].contains(step.string("key").lowercased()))
            acting(intent, description, n, of: steps.count, target: frame,
                   note: pointer ? "Foveo is using the pointer" : nil, change: change ? description : nil)
            guard dwell(Self.dwell(pace: pace)) else { continue }
            if let bound, Self.usesCoordinates(step), resized(bound) {
                results[index] = ["i": n, "status": "failed", "reason": "window_resized"]
                stop = ("stopped", "window_resized", nil, [])
                break
            }
            // The input history belongs to this grant even across a pause.
            // Recheck after the dwell and at dispatch after any reveal or focus wait.
            let stamps = [appInput[n], allowed[n]?.input].compactMap { $0 }
            let page = allowed[n]?.page
            // The bar may dwell longer than a render cycle. The permission
            // stays fixed even if the live button changes again after this lookup.
            let approvedButton: ApprovedButton?
            if page?.permitsRedraw == true {
                guard let bound, let target = step["target"] as? JSONObject,
                      case .node(let fresh, _) = resolve(target, in: bound, includeOffscreen: true),
                      fresh.fingerprint == node?.fingerprint, fresh.enabled, !fresh.secure else {
                    results[index] = ["i": n, "status": "failed", "reason": "target_changed"]
                    stop = ("stopped", "target_changed", "The approved button could not be verified.", [])
                    break
                }
                node = fresh
                approvedButton = ApprovedButton(target: target, current: fresh)
            } else {
                approvedButton = nil
            }
            let dispatchTarget = node?.element ?? approvalTarget
            let dispatchInput = gate.inputStamp
            let dispatchPauses = gate.observe().pauses
            let checkApproval: () -> Outcome? = { [gate, bound] in
                guard !stamps.isEmpty else { return nil }
                func interrupted() -> Bool {
                    let state = gate.observe()
                    let input = gate.inputStamp
                    return state.state != .running || state.pauses != dispatchPauses || stamps.contains { $0 != input }
                }
                if interrupted() { return Outcome(status: "failed", stop: "input_during_approval") }
                if let page {
                    guard let bound, let approvalTarget = dispatchTarget,
                          Self.onOwner(bound.pid, {
                              self.matchesApproval(page, target: approvalTarget, button: approvedButton, in: bound, verb: verb)
                          }) else {
                        return Outcome(status: "failed", stop: "target_changed",
                                       detail: "The approved page or form changed or could not be verified.")
                    }
                }
                if interrupted() { return Outcome(status: "failed", stop: "input_during_approval") }
                return nil
            }
            if let failure = checkApproval(), let reason = failure.stop {
                results[index] = ["i": n, "status": "failed", "reason": reason]
                stop = ("stopped", reason, failure.detail, [])
                break
            }
            // An exact inline check can observe a delayed effect after the
            // initial settle. Pin the field and require a transition, so an
            // already-true assertion can never turn dispatch into proof.
            let expectedChange: (element: AXUIElement, fingerprint: String)? = {
                guard verb == "press", let bound, let expect = step["expect"] as? JSONObject,
                      expect.string("match") == "exact", let wanted = expect["value"] as? String,
                      let target = expect["target"] as? JSONObject,
                      case .node(let field, _) = resolve(target, in: bound),
                      let old = field.valueText, !HandsText.same(old, wanted) else { return nil }
                return (field.element, field.fingerprint)
            }()
            let started = Date()
            gate.acting.value = 1
            gate.pointerInFlight.value = pointer ? 1 : 0
            let sheetsBefore = bound.map(modalCount) ?? 0
            // The app's windows before the step, so a window it brings up after closing a dialog is known as new.
            let windowsBefore = bound.map { current in Set(HandsWindows.list().filter { $0.pid == current.pid }.map(\.id)) } ?? []
            if let bound, let settle { Self.onOwner(bound.pid) { settle.begin() } }
            if let bound { menuWatch.noteStep(window: bound.id) }
            let menusBefore = Self.opensMenu(step, node) ? bound.map { current in
                Self.onOwner(current.pid) { visibleMenuCandidates(current) }
            } ?? [] : []
            guard gate.isRunning else {
                gate.acting.value = 0
                gate.pointerInFlight.value = 0
                if let bound, let settle { Self.onOwner(bound.pid) { settle.end() } }
                continue
            }
            var outcome: Outcome
            var rebound: Bound??
            if verb == "open" {
                let opened = open(step, app: step["app"] != nil ? opening : nil, checkApproval: checkApproval)
                outcome = opened.outcome
                rebound = opened.window
                if rebound == nil, outcome.interrupted {
                    // Paused or stopped before anything opened: the plan keeps its window and the step waits.
                    gate.acting.value = 0
                    gate.pointerInFlight.value = 0
                    if let bound, let settle { Self.onOwner(bound.pid) { settle.end() } }
                    continue
                }
            } else if let calculation = calculations[n], let current = bound, let settle {
                outcome = calculate(calculation.input, display: calculation.display, in: current, settle: settle, pace: pace)
            } else if let item = closedMenuItem, let current = bound, let settle, let opener = menuOpener {
                outcome = reopenAndChoose(item, bound: current, opener: opener, pace: pace, settle: settle)
            } else if let current = bound, let settle {
                // A wait and the pointer gestures keep their own thread (they reach the owner as needed), so
                // the pill stays live while they run.
                outcome = verb == "wait" || verb == "assert" || pointer
                    ? perform(step, node: node, destination: destinations[n], bound: current, pace: pace, settle: settle, checkApproval: checkApproval)
                    : Self.onOwner(current.pid) {
                        perform(step, node: node, destination: destinations[n], bound: current, pace: pace, settle: settle,
                                checkApproval: checkApproval, approvedButton: approvedButton)
                    }
            } else {
                outcome = pause(ms: step["ms"] as? Int ?? 0)
            }
            gate.acting.value = 0
            gate.pointerInFlight.value = 0
            // A check or a wait acts on nothing: one a Pause cut short runs again from the start once the plan
            // runs (a Stop ends it at the top of the loop), never counted as done.
            if outcome.interrupted, outcome.status == "not_run", gate.isPaused { continue }
            if outcome.interrupted, verb == "assert" || verb == "wait", gate.isRunning || gate.isPaused || gate.isStopped { continue }
            // A step that closed its own dialog (TextEdit's Open panel, New Document) while the same app brought
            // up a new document window: the plan carries on there instead of ending with "window closed".
            // A step meant to close its window (Meta+w, Meta+q, the Close button) that did so cleanly is done:
            // the plan has no window after it.
            var windowClosed = false
            let closing = verb != "open" && Self.closes(step, node)
            let newDocument = verb == "key" && HandsRules.chord(step.string("key")) == HandsRules.chord("Meta+n")
                || verb == "press" && node?.name == "New Document"
            if newDocument, let current = bound, outcome.status == "ok" || outcome.verification == "focus_moved",
               gate.isRunning, !gate.recentInput, gate.inputStamp == initialInput, gate.observe().pauses == initialPauses,
               let next = replacement(for: current, before: windowsBefore, timeout: 1.2),
               isFront(ReturnWindow(next)), HandsWindows.sheetElements(of: next.window).isEmpty,
               gate.inputStamp == initialInput, gate.observe().pauses == initialPauses, gate.isRunning, !gate.recentInput {
                rebound = .some(next)
                outcome = Outcome(effect: "confirmed", evidence: "window_opened")
            }
            if verb != "open", rebound == nil, outcome.stop == nil, gate.isRunning, let current = bound,
               closed(current) || (closing && outcome.evidence != "tab_closed" && closes(current, within: 0.6)) {
                if let next = replacement(for: current, before: windowsBefore, timeout: closing ? 0.3 : 1.0) {
                    rebound = .some(next)
                } else if closing {
                    windowClosed = true
                    outcome = Outcome(effect: "confirmed", evidence: "window_closed")
                }
            }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            if !gate.isRunning, outcome.status == "ok" || outcome.interrupted {
                // The person took over while this step was under way: its effect is honestly unknown.
                outcome.status = "unknown"
                outcome.effect = nil
                outcome.evidence = nil
                outcome.verification = nil
                outcome.stop = nil
            }
            // A step that opens a menu: the menu it opened, for the step that chooses in it.
            if outcome.status == "ok", Self.opensMenu(step, node), let current = bound {
                menuOpener = nil
                if let menu = openedMenu(in: current, before: menusBefore, control: node, timeout: 0.5) {
                    menuOpenedBy[n] = menu
                    menuOpener = MenuOpener(step: step, menu: menu, fingerprint: node?.fingerprint, pointer: pointerAt)
                    outcome.effect = "confirmed"
                    outcome.evidence = "menu_opened"
                } else {
                    outcome.effect = "unverified"
                    outcome.evidence = nil
                }
            }
            // Where the plan's keys go next, and whether a selection there is the plan's own.
            if outcome.status == "ok", let current = bound {
                if !["wait", "assert", "scroll", "hover"].contains(verb) { waitingForEditor = false; returnRow = nil }
                switch verb {
                case "press" where current.bundle == "com.apple.finder":
                    finderSelection = node.flatMap { FinderItem.read($0.element, in: current) }
                    focusIntent = nil
                    planSelection = nil
                case "fill", "type", "focus":
                    if let element = outcome.focus ?? node?.element {
                        focusIntent = element
                    }
                    planSelection = nil
                case "key":
                    let key = step.string("key")
                    focusIntent = outcome.focus
                    waitingForEditor = HandsKeys.split(key).base == "Enter"
                    returnRow = destinations[n]?.row
                    if HandsKeys.selects(key) {
                        planSelection = Self.onOwner(current.pid) {
                            guard let expected = outcome.focus, let now = keyboardFocus(current), CFEqual(now, expected) else { return nil }
                            return SelectionMark.read(now)
                        }
                    } else if HandsKeys.replacesSelection(key) || HandsKeys.types(key) {
                        planSelection = nil
                    }
                case "select_text":
                    // The plan made this selection: a key right after it may replace it.
                    if let element = node?.element {
                        focusIntent = element
                        planSelection = Self.onOwner(current.pid) { SelectionMark.read(element) }
                    }
                case "wait", "assert", "scroll", "hover": break
                default:
                    focusIntent = nil
                    planSelection = nil
                }
            }
            // After an open the plan acts in the window it brought forward (or in none, if none came).
            var newTarget: String?
            if windowClosed, let old = bound {
                if let settle { Self.onOwner(old.pid) { settle.end() } }
                desktop.tombstone(old.id)
                bound = nil
                settle = nil
                closedWindow = true
                focusIntent = nil
                planSelection = nil
            }
            if let rebound {
                if let old = bound, let settle { Self.onOwner(old.pid) { settle.end() } }
                bound = rebound
                settle = rebound.map { HandsSettle(pid: $0.pid) }
                newTarget = rebound.map { "window:\($0.id)" }
                if let next = rebound {
                    menuWatch.watch(next.pid)
                    registerOpened(next, step: step, before: windowsBefore, opening: opening)
                    recordWork(next)
                    approvedSize = nil
                    layout = observed[next.id]?.matching(next)?.size ?? windowFrame(next)?.size
                    planImage = nil // A replacement window cannot inherit the original picture.
                    if gate.isRunning { tidyDesktop(keep: next) }
                }
                focusIntent = nil
                planSelection = nil
            }
            var entry: JSONObject = ["i": n, "status": outcome.status, "ms": ms]
            if let refNow { entry["ref_now"] = refNow }
            if let effect = outcome.effect { entry["effect"] = effect }
            if outcome.effect == "confirmed", let evidence = outcome.evidence { entry["evidence"] = evidence }
            if let verification = outcome.verification { entry["verification"] = verification }
            if windowClosed { entry["closed"] = true }
            if let hit = outcome.hit ?? (pointer ? pointerAt?.hits.first?.json : nil) { entry["hit"] = hit }
            if outcome.status == "failed", let reason = outcome.stop { entry["reason"] = String(reason.prefix(64)) }
            if let newTarget { entry["target"] = newTarget }
            results[index] = entry
            if HandsRules.unconfirmed(step, result: entry, mac: true) { unverified.append(n) }
            // Emit exactly once, after any inline expectation and its pause
            // handling have settled the receipt. Never redispatch the action.
            defer {
                var finished: JSONObject = ["kind": "step.finished", "plan_id": planId, "step": n, "do": verb]
                for (key, value) in results[index] where key != "i" { finished[key] = value }
                sink?.event(finished)
            }
            if outcome.status == "ok", outcome.effect == "confirmed", let frame {
                acting(intent, description, n, of: steps.count, target: frame, ripple: verb == "press",
                       change: change ? description : nil)
            }
            if outcome.status == "unknown" {
                cursor += 1
                continue
            }
            if let reason = outcome.stop {
                blockedByMenu = outcome.blockedByMenu
                stop = ("stopped", reason, outcome.detail, [])
                stopNode = node
                if reason == "secure_field" || reason == "secure_input" { handback = true }
                break
            }
            if outcome.verification == "focus_moved", n < steps.count {
                stop = ("stopped", "focus_elsewhere", outcome.detail, [])
                break
            }
            // An app that opened may first ask the person something: the same ask-first rule as at the start.
            if rebound != nil, let next = bound, next.id != startWindow,
               case .refused(let status, let reason) = allowApp(next.app, bundle: next.bundle, planId: planId, step: n, verb: verb, intent: intent,
                                                               unverified: unverified) {
                // (A Pause here asks again before the next step touches the window.)
                stop = (status, reason, nil, [])
                break
            }
            if let expect = step["expect"] as? JSONObject, !windowClosed {
                let checkNode = node ?? (verb == "type" ? outcome.focus.flatMap { focus in
                    bound.flatMap { current in Self.onOwner(current.pid) { owns(focus, in: current) ? HandsAX.node(focus) : nil } }
                } : nil)
                var checked = bound.map { checking(expect, node: checkNode, bound: $0) } ?? ("There is no window to check.", false)
                // A pause while the check was still false is not its answer: wait for Resume and check again (the
                // step is not repeated). A Stop ends the plan as stopped, never as a failed check.
                while checked.failed != nil, checked.interrupted, let current = bound {
                    // Paused as the run loop is: Resume offered, the same nine-minute limit.
                    guard holdWhilePaused() else { break }
                    // Only a running plan reads again: stopped (or anything else) ends here.
                    guard gate.isRunning else { break }
                    checked = checking(expect, node: checkNode, bound: current)
                }
                if gate.isStopped || stop != nil { break }
                let failed = checked.failed
                if let failed {
                    results[index]["status"] = "failed"
                    results[index]["reason"] = "expect_failed"
                    stop = ("stopped", "expect_failed", failed, [])
                    stopNode = node
                    break
                }
                if let field = expectedChange, let bound, rebound == nil,
                   outcome.status == "ok", outcome.verification == nil,
                   ["unverified", "sent"].contains(entry.string("effect")),
                   let target = expect["target"] as? JSONObject, let wanted = expect["value"] as? String,
                   case .node(let fresh, _) = resolve(target, in: bound),
                   CFEqual(field.element, fresh.element), field.fingerprint == fresh.fingerprint,
                   HandsText.exact(fresh.valueText, wanted),
                   gate.isRunning, gate.observe().pauses == dispatchPauses, gate.inputStamp == dispatchInput {
                    results[index]["effect"] = "confirmed"
                    results[index]["evidence"] = "value_changed"
                    unverified.removeAll { $0 == n }
                }
            }
            if step["expect"] == nil, rebound == nil, let bound, modalCount(bound) > sheetsBefore {
                stop = ("stopped", "dialog", nil, [])
                cursor += 1
                break
            }
            cursor += 1
        }

        // No more input will be dispatched. Finish a pending takeover before the passive readback.
        if gate.isPaused { _ = holdWhilePaused() }
        // Finish: the honest result, with fresh refs where the agent needs them.
        let final: (status: String, reason: String)
        if gate.isStopped, stop == nil || stop?.reason == "stopped_by_user" {
            let byYou = gate.current == .stoppedByYou
            let why = gate.lastReason
            final = byYou ? ("stopped_by_user", why == .accessibilityRevoked ? "accessibility_revoked" : "stopped_by_user") : ("stopped", "stopped")
        } else if let stop {
            final = (stop.status, stop.reason)
        } else if !unverified.isEmpty {
            final = ("unconfirmed", "effect_unconfirmed")
        } else {
            final = ("done", "")
        }
        // An ask-first app nobody allowed is never read back to the agent.
        let live = bound.flatMap { final.reason == "app_not_responding" || gone($0) || needsAllow($0.app, bundle: $0.bundle, opened: $0.id != startWindow) ? nil : $0 }
        let moved = bound?.id != startWindow
        var context = ""
        if let stop, final.reason == stop.reason {
            // A failed value comparison must not echo the field in an
            // automatic outline, including when full failure context was requested.
            let valueCheck = ["assert_failed", "expect_failed"].contains(stop.reason) && steps.indices.contains(cursor)
                && (steps[cursor]["expect"] as? JSONObject)?["value"] != nil
            let changedAfterApproval = stop.reason == "target_changed" && allowed[cursor + 1]?.page != nil
            let intro: String
            if stop.reason == "input_during_approval", results.indices.contains(cursor), results[cursor].string("effect") == "sent" {
                intro = "Input interrupted the approved action. Check the result before continuing."
            } else if blockedByMenu { intro = "Dismiss the active menu and check the field before typing." }
            else if valueCheck { intro = "The field check failed." }
            else if changedAfterApproval { intro = "Check the page again before requesting approval." }
            else { intro = Self.reasonText[stop.reason] ?? "Stopped: \(stop.reason)." }
            var parts = [stop.detail ?? "", intro]
            if !stop.candidates.isEmpty { parts.append(stop.candidates.joined(separator: "\n")) }
            else if intro.hasSuffix("Fresh refs:") || intro.hasSuffix("these refs:") {
                if let live {
                    if plan.string("failure_context") == "full" {
                        parts.append(outline(live, maxChars: 4800).text)
                    } else {
                        let node = stopNode, ref = stopRef, near = stopNear
                        parts.append(Self.onOwner(live.pid) { compactContextNow(live, node: node, ref: ref, near: near) })
                    }
                }
            }
            context = parts.filter { !$0.isEmpty }.joined(separator: "\n")
        } else if final.status == "stopped_by_user" {
            context = final.reason == "accessibility_revoked" ? Self.reasonText["accessibility_revoked"]! : "The person stopped the plan. Nothing after that step ran."
        } else if final.status == "stopped" {
            context = "Stopped. Nothing after that step ran."
        } else if let live, plan.string("finish") == "look" || (moved && plan.string("finish") == "diff") {
            // A plan that opened another window reports that window, not a diff against the first one.
            let find = plan["finish_find"] as? String
            let beforeRead = gate.observe()
            let input = gate.inputStamp
            let size = windowFrame(live)?.size
            let fresh = outline(live, find: find, maxChars: 4800)
            if let size, size == windowFrame(live)?.size, !gone(live),
               stateLock.withLock({ ends == planEnds }), beforeRead.state == .running,
               !gate.recentInput, gate.inputStamp == input, gate.observe() == beforeRead {
                context = (moved ? "Now in \(live.app) [window:\(live.id)].\n" : "") + fresh.text
                if fresh.partial { context += "\nThe final look was partial. Missing controls may still be present." }
            } else {
                context = "The work window or focus changed during the final look. Check again before acting."
            }
        } else if let live, plan.string("finish") == "diff" {
            let now = outline(live, maxChars: 6000).text
            let strip: (Substring) -> String = { $0.replacingOccurrences(of: #"\[g\d+:(f\d+:)?e\d+\]"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces) }
            let seen = Set(before.split(separator: "\n").map(strip))
            let added = now.split(separator: "\n").enumerated().filter { $0.offset > 0 && !seen.contains(strip($0.element)) }.map { String($0.element) }
            context = added.isEmpty ? "No new lines in the outline. Check each step’s evidence for value or selection changes." : "Changed in the window:\n" + added.prefix(40).joined(separator: "\n")
        } else if closedWindow, bound == nil {
            context = "The window closed. Open one, or name another target, to carry on."
        } else if moved, bound == nil, plan.string("finish") != "none" {
            context = "No window Foveo can use came forward. Check hands_status for targets."
        }
        if let bound, let settle { Self.onOwner(bound.pid) { settle.end() } }
        // The bar stays for the session: the agent thinks about its next plan, or the person has a turn.
        let text: String
        if final.status == "done" {
            text = "Finished: \(HandsAX.clean(intent, 60))"
        } else if final.status == "unconfirmed" {
            let numbers = unverified.map(String.init).joined(separator: ", ")
            text = "Unconfirmed. Check \(unverified.count == 1 ? "step" : "steps") \(numbers) before continuing."
            context = text + " Do not repeat uncertain actions.\n" + context
        } else if handback {
            text = "Foveo does not type passwords."
        } else {
            let why = (Self.reasonText[final.reason] ?? "").replacingOccurrences(of: " Fresh refs:", with: "").replacingOccurrences(of: " Use one of these refs:", with: "")
            text = final.status == "stopped_by_user" ? "Stopped" : (why.isEmpty ? "Stopped" : "Stopped: \(HandsAX.clean(why, 120))")
        }
        report(.planEnded(status: final.status, text: text, handback: handback))
        var reply = finish(final.status, final.reason, context: context)
        let completed = ["done", "unconfirmed"].contains(final.status)
        if plan.string("proof") == (completed ? "final" : "on_stop") {
            guard let live, !handback, gate.isRunning, !HandsGuard.secureInputOn, completed || final.status == "stopped",
                  HandsGuard.stop(pid: live.pid, window: live.id, title: live.title, chromeHands: chromeHands) == nil else {
                if let bound {
                    stateLock.withLock {
                        if ends == planEnds, observations[bound.id]?.picture?.id == observed[bound.id]?.picture?.id {
                            observations[bound.id]?.picture = nil
                        }
                    }
                }
                reply["proof_error"] = "No safe window available for a picture."
                return complete(reply)
            }
            // A concurrent look or session end wins over an in-flight capture.
            let previous = stateLock.withLock { observations[live.id]?.picture?.id }
            switch picture(live, .window) {
            case .success(let shot):
                let stable = windowFrame(live)?.size == shot.window && !HandsGuard.secureInputOn
                let accepted = stateLock.withLock { () -> Bool in
                    guard ends == planEnds, observations[live.id]?.picture?.id == previous else { return false }
                    guard stable, gate.isRunning else {
                        observations[live.id]?.picture = nil
                        return false
                    }
                    let panel = observations[live.id]?.matching(live)?.panel
                    observations[live.id] = Observation(pid: live.pid, window: live.window, size: shot.window,
                        generation: shot.map.generation, picture: Picture(map: shot.map), panel: panel)
                    return true
                }
                guard accepted else {
                    reply["proof_error"] = "Capture interrupted."
                    return complete(reply)
                }
                reply["image"] = shot.url
                reply["image_meta"] = shot.meta
            case .failure(let failure):
                stateLock.withLock {
                    if observations[live.id]?.picture?.id == previous { observations[live.id]?.picture = nil }
                }
                reply["proof_error"] = failure.note
            }
        }
        return complete(reply)
    }

    /// Browser UI only. Never count tabs rendered by a page or infer a new
    /// tab from a changed title, a moved caret or the number of app windows.
    private struct BrowserTabs {
        typealias Element = HandsRefs.AXElementKey
        let members: Set<Element>
        let selected: Element?
        let safariGroup: Element?

        static func read(_ bound: Bound) -> BrowserTabs? {
            var members = Set<Element>()
            var active = Set<Element>()
            var groups = [HandsNode]()
            let partial = HandsAX.walk(bound.window, budget: 0.3, maxNodes: 750, strict: true, includeOffscreen: true) { item, _, _ in
                if ["AXWebArea", "AXSheet", "AXMenu", "AXPopover"].contains(item.axRole) { return false }
                if item.axRole == "AXTabGroup" { groups.append(item) }
                guard item.role == "tab" else { return true }
                let key = Element(element: item.element)
                members.insert(key)
                if item.selected { active.insert(key) }
                return false
            }
            guard !partial else { return nil }
            // Safari hides the buttons for a single page. With two tabs the
            // native buttons are outside the group. The group can contain
            // just the loaded page even when both buttons remain visible.
            var group: Element?
            if bound.bundle == "com.apple.Safari", groups.count == 1, let strip = groups.first,
               !strip.visibleSubset, !strip.childrenFailed {
                if members.isEmpty, strip.children.count == 1 {
                    return BrowserTabs(members: [], selected: nil, safariGroup: Element(element: strip.element))
                }
                if members.count == 2, (1...2).contains(strip.children.count) {
                    group = Element(element: strip.element)
                }
            }
            guard active.count == 1, let selected = active.first else { return nil }
            return BrowserTabs(members: members, selected: selected, safariGroup: group)
        }

        func confirms(_ after: BrowserTabs, opening: Bool) -> Bool {
            let larger = opening ? after : self
            let smaller = opening ? self : after
            guard let selected = larger.selected else { return false }
            if smaller.members.isEmpty {
                guard let group = smaller.safariGroup else { return false }
                return larger.safariGroup == group && larger.members.count == 2
            }
            return larger.members.count == smaller.members.count + 1 &&
                larger.members.subtracting([selected]) == smaller.members
        }
    }

    private func tabResult(_ bound: Bound, opening: Bool, before: BrowserTabs?, previous: AXUIElement) -> Outcome {
        var result = Outcome(effect: "sent", verification: "dispatch_only", focus: previous)
        let end = ProcessInfo.processInfo.systemUptime + 1.4
        let stamp = gate.inputStamp
        repeat {
            guard gate.isRunning, !gate.recentInput, gate.inputStamp == stamp,
                  !liveInput || NSWorkspace.shared.frontmostApplication?.processIdentifier == bound.pid else { break }
            // The focused window may briefly be unreadable while a tab
            // attaches. A different window is a definite ownership change.
            guard let focused = HandsAX.focusedWindow(pid: bound.pid) else {
                Thread.sleep(forTimeInterval: 0.04)
                continue
            }
            guard CFEqual(focused, bound.window), keyboardWindow(bound) else { break }
            if let before, let after = BrowserTabs.read(bound), before.confirms(after, opening: opening),
               keyboardWindow(bound), gate.isRunning, !gate.recentInput, gate.inputStamp == stamp {
                result = Outcome(effect: "confirmed", evidence: opening ? "tab_opened" : "tab_closed", focus: previous)
            }
            // Only a new tab's own address field can become the next
            // keyboard destination. Never inherit a field in another page.
            if opening, let focus = keyboardFocus(bound), let address = HandsAX.node(focus),
               Self.browserChrome(address, bundle: bound.bundle), !address.secure {
                result.focus = focus
            }
            if result.evidence != nil || before == nil { break }
            Thread.sleep(forTimeInterval: 0.04)
        } while ProcessInfo.processInfo.systemUptime < end
        if !keyboardWindow(bound), !HandsAX.isGone(bound.window), !closed(bound),
           HandsWindows.sheetElements(of: bound.window).isEmpty {
            var moved = focusFailure(bound, "The shortcut was already sent. Inspect the tab strip before continuing.")
            moved.effect = "sent"
            moved.verification = "focus_moved"
            return moved
        }
        return result
    }

    /// Chords that close the front window or quit its app (quitting still asks first), and the Close button.
    static let closeChords = Set(["Meta+w", "Meta+Shift+w", "Meta+Alt+w", "Meta+q"].map(HandsRules.chord))

    static func closes(_ step: JSONObject, _ node: HandsNode?) -> Bool {
        switch step.string("do") {
        case "key": return closeChords.contains(HandsRules.chord(step.string("key")))
        case "press": return node?.subrole == "AXCloseButton"
        default: return false
        }
    }

    /// A window a step brought up joins the session: launched when its app was not running before the plan
    /// opened it, opened when it is new, and the person's own (borrowed) when it was already there.
    private func registerOpened(_ window: Bound, step: JSONObject, before: Set<CGWindowID>, opening: HandsApps.Found?) {
        let origin: HandsAgentWindow.Origin
        if step.string("do") == "open" {
            let (launched, existed) = stateLock.withLock { (openedFresh[window.pid] ?? false, openedBefore.contains(window.id)) }
            origin = existed ? .borrowed : (launched ? .launched : .opened)
        } else {
            origin = before.contains(window.id) ? .borrowed : .opened
        }
        desktop.register(window.id, pid: window.pid, bundle: window.bundle, origin: origin)
        // A single launch may show multiple documents. Only include windows of the
        // just-launched process, observed during this open, never later arrivals.
        if origin == .launched, gate.isRunning, !gate.recentInput {
            let existing = stateLock.withLock { openedBefore }
            let documents = HandsWindows.list().filter { $0.pid == window.pid && $0.id != window.id && !existing.contains($0.id) && $0.onScreen }
            if !documents.isEmpty {
                let roles = Self.onOwner(window.pid) { HandsWindows.subroles(window.pid) }
                for info in documents where roles[info.id] == "AXStandardWindow" && gate.isRunning && !gate.recentInput {
                    guard HandsGuard.stop(pid: info.pid, window: info.id, title: info.title, chromeHands: chromeHands) == nil else { continue }
                    desktop.register(info.id, pid: info.pid, bundle: window.bundle, origin: .launched)
                }
                desktop.used(window.id)
            }
        }
    }

    /// Before the pointer moves: the bar glides clear of what it will touch, the gate learns where the bar went,
    /// and the glide settles (at most a quarter second). A main thread too busy to answer leaves the bar where
    /// the gate already has it, and the occlusion check uses that.
    private func clearPath(_ keepOut: [CGRect]) {
        let before = gate.pillFrame
        guard let after = Self.onMain(timeout: 0.5, { [weak self] in self?.session?.clearPath(keepOut) }) else { return }
        gate.setPill(after)
        if after != before, after != nil { Thread.sleep(forTimeInterval: 0.25) }
    }

    /// Main-thread work, waited for up to `timeout`; nil if the main thread did not get to it in time. Runs in
    /// every common run loop mode, so an open menu or sheet does not hold it up.
    static func onMain<T>(timeout: TimeInterval, _ work: @escaping @MainActor () -> T) -> T? {
        if Thread.isMainThread { return MainActor.assumeIsolated { work() } }
        let hop = HandsHop<T>()
        let done = DispatchSemaphore(value: 0)
        let main = CFRunLoopGetMain()
        CFRunLoopPerformBlock(main, CFRunLoopMode.commonModes.rawValue) {
            hop.result = MainActor.assumeIsolated { work() }
            done.signal()
        }
        CFRunLoopWakeUp(main)
        guard done.wait(timeout: .now() + timeout) == .success else { return nil }
        return hop.result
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

    /// Keep the actual AX objects across dwell, an approval and a pause. Another field can
    /// have exactly the same name, role and value, even within the same document.
    private struct KeyboardDestination {
        let focused: AXUIElement
        let target: AXUIElement
        let range: String?
        var row: AXUIElement?
        var item: FinderItem?
        var panelShortcut: (input: Int64, pauses: Int64, folder: String?)?
    }

    private func owns(_ element: AXUIElement, in bound: Bound) -> Bool {
        if let panel = bound.panel { return CFEqual(element, panel.field) && panel.current(bound) }
        if let match = isFinderEditor(element, in: bound) { return match }
        return HandsAX.windowID(bound.window) == bound.id && HandsAX.belongs(element, to: bound.window)
    }

    /// Native checkboxes and popups use direct Accessibility actions in the
    /// same sheets and palettes a look can address. Web and editable controls
    /// still require the document itself because they can receive keystrokes.
    private func currentChoice(_ node: HandsNode, in bound: Bound) -> HandsNode? {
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
    private func changeChoice(_ node: HandsNode, to desired: Bool?, in bound: Bound,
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
            let result = AXUIElementPerformAction(fresh.element, kAXPressAction as CFString)
            guard axDone(result) else { return Outcome(status: "failed", stop: "step_failed") }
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
            guard let desired, let checked = current.checked else { return sent }
            return checked == desired ? Outcome(effect: "confirmed", evidence: "checked_changed")
                : Outcome(effect: "noop", stop: "noop")
        }
        guard let page, pageChoice, !duplicateBefore, HandsAX.isInside(page, bound.window) else {
            return changed("The original control disappeared or no longer has a unique identity in this document.", sent: true)
        }
        // The old checkbox can answer AX reads while Chrome publishes the
        // new tree. Give a still-live original more time to be replaced.
        // App-wide notifications can extend the wait up to the cap, but
        // only observations of this page can confirm or refute the change.
        var previous: HandsNode?
        for attempt in 0..<5 {
            if attempt > 0 {
                let original = previous.map { CFEqual($0.element, node.element) } == true
                settle.wait(quiet: original ? 0.2 : 0.08, cap: 0.25)
            }
            guard uninterrupted(), HandsAX.isInside(page, bound.window) else { break }
            let after = matching(page)
            if after.matches.count > 1 { return changed("More than one control now has that name and role.", sent: true) }
            guard !after.partial, let one = after.matches.first, one.fingerprint == node.fingerprint,
                  uniqueBefore || CFEqual(one.element, node.element),
                  let owner = Self.webArea(of: one.element), CFEqual(owner, page),
                  let verified = currentChoice(one, in: bound), uninterrupted() else {
                previous = nil
                continue
            }
            if let prior = previous, CFEqual(prior.element, verified.element), prior.checked == verified.checked {
                guard let desired else { return sent }
                if verified.checked == desired { return Outcome(effect: "confirmed", evidence: "checked_changed") }
            }
            previous = verified
        }
        return changed("The replacement did not confirm a unique identity and requested state.", sent: true)
    }

    /// An inactive application's menu describes its current document, not every
    /// window of that process. Reading never raises it or changes keyboard focus.
    private func menuWindow(_ bound: Bound) -> Bool {
        guard HandsWindows.sheetElements(of: bound.window).isEmpty else { return false }
        let app = AXUIElementCreateApplication(bound.pid)
        HandsAX.setTimeout(app)
        guard let current = HandsAX.related(app, kAXFocusedWindowAttribute) ?? HandsAX.related(app, kAXMainWindowAttribute) else { return false }
        return CFEqual(current, bound.window) && HandsAX.windowID(current) == bound.id
    }

    /// AppKit can expose a Save sheet as the keyboard window. Only the single
    /// sheet attached to this document, with its own focused name field, counts.
    struct SavePanel {
        let sheet: AXUIElement
        let field: AXUIElement
        let save: AXUIElement
        let cancel: AXUIElement

        var location: AXUIElement?
        // Remember the transition, without making the new field addressable
        // until a separate semantic look confirms it is still the active one.
        var openedPicker: (sheet: AXUIElement, field: AXUIElement)?
        var needsLook = false

        static let goToFolder = HandsRules.chord("Meta+Shift+g")
        static let allowedKeys: Set<String> = ["Escape", "Enter", "Meta+a", goToFolder]

        /// AppKit puts the file browser before the collapse button in an
        /// expanded sheet. Find the panel controls without traversing any
        /// rows, leaving the ordinary outline budget for the file list.
        func leadingControls() -> [AXUIElement] {
            guard location == nil else { return [field] }
            var controls = [field, save, cancel]
            HandsAX.walk(sheet, budget: 0.12, maxNodes: 96) { node, depth, _ in
                if depth == 0 { return true }
                if node.role == "disclosure", node.frame?.isEmpty != true {
                    controls.append(node.element)
                }
                return !["AXBrowser", "AXOutline", "AXTable", "AXList", "AXRow", "AXSheet", "AXMenu"].contains(node.axRole)
                    && !HandsMacExecutor.isSidebar(node)
            }
            return controls
        }

        func routesFolderKey(_ key: String) -> Bool {
            location == nil ? HandsRules.chord(key) == Self.goToFolder : key == "Enter"
        }

        /// A failed AX read and a dismissed sheet can both yield an empty list.
        /// Require a live document and positive evidence the old sheet went away.
        func dismissed(_ bound: Bound) -> Bool {
            let target = location ?? sheet
            let parent = location == nil ? bound.window : sheet
            guard HandsAX.windowID(bound.window) == bound.id,
                  let children = HandsAX.attribute(parent, kAXChildrenAttribute) as? [AXUIElement],
                  !children.contains(where: { CFEqual($0, target) }),
                  HandsWindows.sheetElements(of: parent).isEmpty else { return false }
            return HandsAX.isGone(target)
        }

        static func read(_ bound: Bound, previous: SavePanel?) -> SavePanel? {
            let sheets = HandsWindows.sheetElements(of: bound.window)
            // Go to Folder has its own focused field. Only a new look at the
            // single child sheet of the previously identified Save panel may bind it.
            if let previous, sheets.count == 1, let sheet = sheets.first, CFEqual(sheet, previous.sheet),
               let field = HandsAX.focusedElement(pid: bound.pid),
               let child = previous.folderSheet(field: field), HandsAX.pid(child) == bound.pid,
               HandsAX.isInside(field, child),
               let node = HandsAX.node(field), ["textbox", "combobox"].contains(node.role),
               node.focused, !node.secure, !node.refuses {
                let panel = SavePanel(sheet: sheet, field: field, save: previous.save, cancel: previous.cancel,
                                      location: child, openedPicker: previous.openedPicker)
                return panel.current(bound) ? panel : nil
            }
            guard sheets.count == 1, let sheet = sheets.first, HandsAX.pid(sheet) == bound.pid,
                  let field = HandsAX.focusedElement(pid: bound.pid), HandsAX.isInside(field, sheet),
                  let node = HandsAX.node(field), node.axRole == "AXTextField", node.role == "textbox",
                  !node.secure, !node.refuses, node.focused else { return nil }
            var save = HandsAX.related(sheet, kAXDefaultButtonAttribute)
            var cancel = HandsAX.related(sheet, kAXCancelButtonAttribute)
            if save == nil || cancel == nil {
                HandsAX.walk(sheet, budget: 0.18, maxNodes: 240) { item, _, _ in
                    if item.axRole == "AXButton" {
                        if item.name == "Save" { save = item.element }
                        if item.name == "Cancel" { cancel = item.element }
                    }
                    return !["AXScrollArea", "AXTable", "AXOutline", "AXBrowser"].contains(item.axRole)
                }
            }
            guard let save, let cancel, HandsAX.isInside(save, sheet), HandsAX.isInside(cancel, sheet),
                  HandsAX.node(save)?.name == "Save", HandsAX.node(cancel)?.name == "Cancel",
                  node.identifier.lowercased().contains("save") || node.name.lowercased().contains("save as")
                    || node.identifier == "NSSavePanelNameField" else { return nil }
            return SavePanel(sheet: sheet, field: field, save: save, cancel: cancel)
        }

        private func folderSheet(field: AXUIElement) -> AXUIElement? {
            let nested = HandsWindows.sheetElements(of: sheet)
            guard nested.count == 1, let child = nested.first,
                  HandsWindows.sheetElements(of: child).isEmpty else { return nil }
            if let openedPicker {
                guard CFEqual(child, openedPicker.sheet), CFEqual(field, openedPicker.field) else { return nil }
            }
            // AppKit no longer announces Go to Folder on a repeat visit.
            // Without the prompt, require both objects captured at dispatch
            // and the complete native layout. Never inspect suggestion names.
            var prompt = false, table = false, unexpected = false
            var fields = 0, buttons = 0
            var layout = [String]()
            let partial = HandsAX.walk(child, budget: 0.2, maxNodes: 48, strict: true, includeOffscreen: true) { item, depth, parents in
                if depth == 1 { layout.append(item.axRole) }
                if item.identifier.lowercased().contains("gotofolder") { prompt = true }
                if depth > 0, item.axRole == "AXSheet" { unexpected = true; return false }
                switch item.axRole {
                case "AXSheet", "AXStaticText":
                    let label = HandsRules.words(item.name).joined(separator: " ")
                    if label == "go to folder" || label == "go to the folder" { prompt = true }
                case "AXTextField", "AXComboBox":
                    fields += 1
                    if !CFEqual(item.element, field) { unexpected = true }
                    return false
                case "AXButton" where depth == 1:
                    // The full AppKit tree includes a button beside the path
                    // field. It is never a press target in this nested sheet.
                    buttons += 1
                    return false
                case "AXScrollArea", "AXGroup": break
                case "AXTable":
                    if table || depth != 2 || parents.last?.axRole != "AXScrollArea" { unexpected = true }
                    table = true
                    return false
                case "AXScrollBar": return false
                default: unexpected = true
                }
                return true
            }
            let captured = openedPicker != nil && layout == ["AXStaticText", "AXButton", "AXTextField", "AXScrollArea"]
            guard !partial, !unexpected, fields == 1, buttons <= 1, table, prompt || captured else { return nil }
            return child
        }

        func attached(_ bound: Bound) -> Bool {
            guard HandsAX.windowID(bound.window) == bound.id, HandsAX.pid(sheet) == bound.pid,
                  HandsWindows.sheetElements(of: bound.window).contains(where: { CFEqual($0, sheet) }),
                  HandsAX.pid(field) == bound.pid, HandsAX.isInside(field, location ?? sheet),
                  HandsAX.string(field, kAXRoleAttribute) != nil else { return false }
            guard let location else { return true }
            return HandsWindows.sheetElements(of: sheet).contains(where: { CFEqual($0, location) })
        }

        func current(_ bound: Bound) -> Bool {
            guard !needsLook else { return false }
            let sheets = HandsWindows.sheetElements(of: bound.window)
            guard sheets.count == 1, let now = sheets.first, CFEqual(now, sheet),
                  HandsAX.windowID(bound.window) == bound.id, HandsAX.pid(sheet) == bound.pid,
                  let active = HandsAX.focusedWindow(pid: bound.pid),
                  CFEqual(active, bound.window) || CFEqual(active, sheet) || location.map({ CFEqual(active, $0) }) == true,
                  let owner = HandsAX.focusedElement(pid: bound.pid), CFEqual(owner, field),
                  HandsAX.isInside(field, location ?? sheet), HandsAX.pid(field) == bound.pid,
                  let node = HandsAX.node(field), node.focused, !node.secure, !node.refuses else { return false }
            let nested = HandsWindows.sheetElements(of: sheet)
            if let location {
                // AppKit rebuilds the background panel as it displays path
                // completions. Only the exact previously identified child and
                // field may receive input. A new look must rebind Save afterwards.
                return nested.count == 1 && CFEqual(nested[0], location) && CFEqual(active, location)
                    && HandsAX.pid(location) == bound.pid && HandsWindows.sheetElements(of: location).isEmpty
                    && ["textbox", "combobox"].contains(node.role)
            }
            return nested.isEmpty && HandsAX.isInside(save, sheet) && HandsAX.isInside(cancel, sheet)
                && HandsAX.node(save)?.name == "Save" && HandsAX.node(cancel)?.name == "Cancel"
        }
    }

    /// Only observe the immediate result of the verified shortcut. Never
    /// authorize another child that later appears in the same Save panel.
    private func observeFolderPicker(_ bound: Bound, input: Int64, pauses: Int64, settle: HandsSettle) {
        guard let panel = bound.panel, panel.location == nil else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.55
        var first: AXUIElement?
        while gate.isRunning, gate.inputStamp == input, gate.observe().pauses == pauses, takeover.isActive,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == bound.pid {
            let nested = HandsWindows.sheetElements(of: panel.sheet)
            if let child = nested.first {
                guard nested.count == 1, HandsAX.pid(child) == bound.pid else { return }
                if let first, !CFEqual(first, child) { return }
                first = child
                if HandsAX.focusedWindow(pid: bound.pid).map({ CFEqual($0, child) }) == true,
                   let field = HandsAX.focusedElement(pid: bound.pid), HandsAX.isInside(field, child),
                   let node = HandsAX.node(field), ["textbox", "combobox"].contains(node.role),
                   node.focused, !node.secure, !node.refuses,
                   gate.isRunning, gate.inputStamp == input, gate.observe().pauses == pauses {
                    stateLock.withLock {
                        guard let prior = observations[bound.id]?.matching(bound)?.panel, prior.location == nil,
                              CFEqual(prior.sheet, panel.sheet), CFEqual(prior.field, panel.field) else { return }
                        observations[bound.id]?.panel?.openedPicker = (child, field)
                    }
                    return
                }
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else { return }
            settle.wait(quiet: 0.02, cap: 0.04)
        }
    }

    private func keyboardWindow(_ bound: Bound) -> Bool {
        if let panel = bound.panel {
            return (!liveInput || NSWorkspace.shared.frontmostApplication?.processIdentifier == bound.pid) && panel.current(bound)
        }
        guard !liveInput || NSWorkspace.shared.frontmostApplication?.processIdentifier == bound.pid,
              HandsWindows.sheetElements(of: bound.window).isEmpty else { return false }
        if hasFinderEditor(bound) { return true }
        guard let focused = HandsAX.focusedWindow(pid: bound.pid) else { return false }
        return CFEqual(focused, bound.window) && HandsAX.windowID(focused) == bound.id
    }

    /// A Finder shortcut acts on the selection, even if a different item
    /// was named in an earlier step. Pin the row and its visible name together.
    private struct FinderItem {
        let list: AXUIElement
        let row: AXUIElement
        let label: AXUIElement
        let name: String

        static func read(_ element: AXUIElement, in bound: Bound) -> FinderItem? {
            guard bound.bundle == "com.apple.finder", HandsAX.belongs(element, to: bound.window) else { return nil }
            var row: AXUIElement?
            var parent: AXUIElement? = element
            for _ in 0..<12 {
                guard let here = parent, let role = HandsAX.string(here, kAXRoleAttribute) else { break }
                if role == "AXRow" { row = here }
                if ["AXTable", "AXOutline", "AXList"].contains(role), let row {
                    var label: HandsNode?
                    HandsAX.walk(row, budget: 0.1, maxNodes: 80) { node, _, _ in
                        if label == nil, !node.secure, ["AXTextField", "AXStaticText"].contains(node.axRole),
                           !(node.valueText ?? node.name).isEmpty { label = node }
                        return label == nil
                    }
                    guard let label, let name = label.valueText ?? (label.name.isEmpty ? nil : label.name) else { return nil }
                    return FinderItem(list: here, row: row, label: label.element, name: name)
                }
                parent = HandsAX.parent(here)
            }
            return nil
        }

        func selected(in bound: Bound) -> Bool {
            guard HandsAX.belongs(list, to: bound.window), HandsMacExecutor.selectedRow(list) == row,
                  HandsAX.isInside(label, row), let current = HandsAX.node(label), !current.secure else { return false }
            return (current.valueText ?? current.name) == name
        }
    }

    /// Finder can attach its temporary name editor directly to AXApplication.
    /// Only bind it in response to our Return on one verified item. The field
    /// must overlap that row and initially contain exactly its visible name.
    private struct FinderEditor {
        let item: FinderItem
        let field: AXUIElement
        let keyWindow: AXUIElement?

        // The temporary editor can be Finder's key window, or leave AXFocusedWindow
        // empty. The main window must still be the original list. Never let a
        // different document, a dialog or a replacement editor inherit this binding.
        private func ownerMatches(_ bound: Bound) -> Bool {
            let active = HandsAX.focusedWindow(pid: bound.pid)
            guard active == keyWindow else { return false }
            if let active, CFEqual(active, bound.window) { return true }
            let app = AXUIElementCreateApplication(bound.pid)
            HandsAX.setTimeout(app)
            guard let main = HandsAX.related(app, kAXMainWindowAttribute), CFEqual(main, bound.window) else { return false }
            guard let active else { return true }
            if CFEqual(active, field) { return true }
            guard let role = HandsAX.string(active, kAXRoleAttribute), role == "AXWindow",
                  !HandsWindows.documentSubroles.contains(HandsAX.string(active, kAXSubroleAttribute) ?? "") else { return false }
            return HandsAX.related(field, kAXWindowAttribute).map { CFEqual($0, active) } == true
        }

        func current(_ bound: Bound) -> Bool {
            guard HandsAX.pid(field) == bound.pid, HandsAX.windowID(bound.window) == bound.id,
                  ownerMatches(bound),
                  HandsWindows.sheetElements(of: bound.window).isEmpty,
                  HandsAX.focusedElement(pid: bound.pid).map({ CFEqual($0, field) }) == true,
                  HandsAX.belongs(item.list, to: bound.window),
                  HandsMacExecutor.selectedRow(item.list) == item.row,
                  let row = HandsAX.node(item.row)?.frame, let editor = HandsAX.node(field),
                  editor.axRole == "AXTextField", editor.role == "textbox", !editor.refuses, !editor.secure,
                  let frame = editor.frame, !frame.isEmpty, frame.intersects(row),
                  HandsMacExecutor.selectedRange(field) != nil else { return false }
            return HandsAX.isInside(field, item.row) ||
                HandsAX.parent(field).flatMap { HandsAX.string($0, kAXRoleAttribute) } == "AXApplication"
        }
    }

    private func hasFinderEditor(_ bound: Bound) -> Bool {
        guard bound.bundle == "com.apple.finder", let editor = stateLock.withLock({ finderEditor }) else { return false }
        return editor.current(bound)
    }

    private func isFinderEditor(_ element: AXUIElement, in bound: Bound) -> Bool? {
        guard bound.bundle == "com.apple.finder", let editor = stateLock.withLock({ finderEditor }),
              CFEqual(element, editor.field) else { return nil }
        return editor.current(bound)
    }

    private func beginRename(_ item: FinderItem, in bound: Bound) -> Outcome {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.6
        repeat {
            guard gate.isRunning, !gate.recentInput,
                  !liveInput || NSWorkspace.shared.frontmostApplication?.processIdentifier == bound.pid else { break }
            if let focus = HandsAX.focusedElement(pid: bound.pid), !CFEqual(focus, item.list) {
                let edit = FinderEditor(item: item, field: focus, keyWindow: HandsAX.focusedWindow(pid: bound.pid))
                if edit.current(bound), let value = HandsAX.string(focus, kAXValueAttribute),
                   !value.isEmpty, value == item.name || (value as NSString).deletingPathExtension == item.name
                    || (item.name as NSString).deletingPathExtension == value,
                   gate.isRunning, !gate.recentInput {
                    stateLock.withLock { finderEditor = edit }
                    var result = Outcome(effect: "confirmed", evidence: "focus_changed")
                    result.focus = focus
                    return result
                }
            }
            Thread.sleep(forTimeInterval: 0.025)
        } while ProcessInfo.processInfo.systemUptime < deadline
        var issue = focusFailure(bound, "Return was sent. Check the selected item and its name field before editing.")
        issue.effect = "sent"
        issue.verification = "focus_moved"
        return issue
    }

    /// Some lists keep AX focus while a single selected row owns the inline editor.
    /// Neither the selected row nor a matching name alone is a keyboard destination.
    private static func selectedRow(_ list: AXUIElement) -> AXUIElement? {
        guard let role = HandsAX.string(list, kAXRoleAttribute),
              ["AXTable", "AXOutline", "AXList", "AXBrowser"].contains(role),
              let rows = (HandsAX.attribute(list, kAXSelectedRowsAttribute) ?? HandsAX.attribute(list, kAXSelectedChildrenAttribute)) as? [AXUIElement],
              rows.count == 1, let row = rows.first, HandsAX.isInside(row, list) else { return nil }
        return row
    }

    private static func inlineEditor(_ list: AXUIElement) -> AXUIElement? {
        guard let row = selectedRow(list) else { return nil }
        var editors = [AXUIElement]()
        let partial = HandsAX.walk(row, budget: 0.08, maxNodes: 80, strict: true, includeOffscreen: true) { item, _, _ in
            if item.focused, item.role == "textbox" { editors.append(item.element) }
            return true
        }
        guard !partial, editors.count == 1, let editor = editors.first, HandsAX.isInside(editor, row),
              let field = HandsAX.node(editor), field.focused, field.secure || (field.enabled && selectedRange(editor) != nil) else { return nil }
        return editor
    }

    private func keyboardFocus(_ bound: Bound, matching intended: AXUIElement? = nil, afterReturn: AXUIElement? = nil) -> AXUIElement? {
        guard let owner = HandsAX.focusedElement(pid: bound.pid), owns(owner, in: bound),
              keyboardWindow(bound) else { return nil }
        let focused = Self.inlineEditor(owner) ?? owner
        guard CFEqual(owner, focused) || owns(focused, in: bound) else { return nil }
        if let intended, !CFEqual(focused, intended) {
            // Return can open the editor after the step settles. Only accept a new
            // focused field within the original list's one selected row.
            if let row = afterReturn, owns(intended, in: bound), Self.selectedRow(intended) == row,
               HandsAX.isInside(focused, row), let field = HandsAX.node(focused),
               field.role == "textbox", field.focused, !field.secure, Self.selectedRange(focused) != nil { return focused }
            guard owns(intended, in: bound), let role = HandsAX.node(intended)?.role,
                  ["textbox", "searchbox", "combobox"].contains(role),
                  HandsAX.isInside(focused, intended, limit: 6) else { return nil }
        }
        return focused
    }

    private func focusFailure(_ bound: Bound, _ issue: String = "The intended field does not have keyboard focus.") -> Outcome {
        let front = NSWorkspace.shared.frontmostApplication
        let actual = (liveInput ? front?.processIdentifier : bound.pid).flatMap { HandsAX.focusedWindow(pid: $0) }.flatMap(HandsAX.windowID)
        let name = HandsAX.clean(front?.localizedName ?? "unknown app", 60)
        let window = actual.map { "window:\($0)" } ?? "unknown"
        let same = actual == bound.id && (!liveInput || front?.processIdentifier == bound.pid)
        let location = same ? "The same window is in front, but its keyboard control changed or is unavailable."
            : "Target window:\(bound.id), keyboard window: \(window). In front: \(name)."
        return Outcome(status: "failed", stop: "focus_elsewhere", detail: "\(location) \(issue)")
    }

    /// During activation the focused window can be ready before its keypad.
    /// Wait only for a complete read. Never send a probe key or steal focus.
    private func initialKeypad(_ bound: Bound) -> HandsCalculator? {
        let until = ContinuousClock.now + .milliseconds(500)
        let stamp = gate.inputStamp
        let pauses = gate.observe().pauses
        repeat {
            guard gate.isRunning, !gate.recentInput, gate.inputStamp == stamp,
                  gate.observe().pauses == pauses, calculatorReady(bound) else { return nil }
            if let pad = HandsCalculator.read(bound), pad.hasDigits { return pad }
            Thread.sleep(forTimeInterval: 0.035)
        } while ContinuousClock.now < until
        return nil
    }

    private func calculatorReady(_ bound: Bound) -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier == bound.pid,
              app.bundleIdentifier == bound.bundle, app.bundleURL?.path == "/System/Applications/Calculator.app",
              HandsAX.openMenus(pid: bound.pid).isEmpty, menuWatch.menus(pid: bound.pid).isEmpty,
              keyboardWindow(bound), !HandsGuard.secureInputOn else { return false }
        // No focused child is normal on the keypad. Never redirect input
        // intended for another window, an editor or a selection to a button.
        if let owner = HandsAX.focusedElement(pid: bound.pid) {
            guard HandsAX.pid(owner) == bound.pid, let node = HandsAX.node(owner), !node.secure,
                  SelectionMark.read(owner) == nil else { return false }
            // Calculator can expose an AXUnknown placeholder with no window
            // relationship. It never receives the action. Reject any other owner.
            if node.axRole == "AXUnknown" {
                for attribute in [kAXWindowAttribute, kAXTopLevelUIElementAttribute] {
                    if let window = HandsAX.related(owner, attribute), !CFEqual(window, bound.window) { return false }
                }
            } else {
                guard owns(owner, in: bound), ["AXWindow", "AXGroup", "AXStaticText", "AXButton"].contains(node.axRole) else { return false }
            }
        }
        return true
    }

    private func calculate(_ input: String, display: [String], in bound: Bound, settle: HandsSettle, pace: String) -> Outcome {
        let pauses = gate.observe().pauses
        var expected = display
        let partial = Outcome(status: "failed", stop: "fill_unverified",
                              detail: "Calculator may have received part of the expression. Check the display before continuing.")
        for (index, symbol) in input.enumerated() {
            guard let pad = HandsCalculator.read(bound), pad.display == expected,
                  let button = pad.button(symbol, in: bound), actions(button.element).contains(kAXPressAction as String),
                  calculatorReady(bound) else {
                return Outcome(status: "failed", stop: "target_changed", detail: "Check the Calculator display before continuing.")
            }
            if gate.recentInput { _ = gate.pauseByYou(.key) }
            guard gate.isRunning, gate.observe().pauses == pauses else {
                // Never resume in the middle of an expression or run its next step.
                return index == 0 || gate.isStopped ? Outcome(status: "not_run", interrupted: true) : partial
            }
            let sent = AXUIElementPerformAction(button.element, kAXPressAction as CFString)
            // Read only. A timeout or an unchanged display never earns a second press.
            let deadline = ContinuousClock.now + .milliseconds(600)
            var updated: [String]?
            repeat {
                settle.wait(quiet: Self.settleQuiet(pace: pace))
                if gate.recentInput { _ = gate.pauseByYou(.key) }
                guard gate.isRunning, gate.observe().pauses == pauses else {
                    return gate.isStopped ? Outcome(status: "unknown", interrupted: true) : partial
                }
                guard keyboardWindow(bound) else { return focusFailure(bound, "Check the calculation before continuing.") }
                if let next = HandsCalculator.read(bound), next.display != expected {
                    updated = next.display
                    break
                }
            } while ContinuousClock.now < deadline
            guard sent == .success, let updated else { return partial }
            expected = updated
        }
        return Outcome(effect: "confirmed", evidence: "display_changed")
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

    private static func selectionRange(_ element: AXUIElement) -> CFRange? {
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
    private func openedMenu(in bound: Bound, before: [AXUIElement], control: HandsNode?, timeout: TimeInterval) -> AXUIElement? {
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

    /// Never read a selection from whichever document happens to be in front.
    private func selectionGuard(_ step: JSONObject, element: AXUIElement, selection: SelectionMark?) -> (reason: String, detail: String)? {
        let key = step.string("key")
        guard step.string("do") == "type" || HandsKeys.replacesSelection(key) else { return nil }
        // Return in a one-line field submits it rather than typing over what is selected there.
        let role = HandsAX.string(element, kAXRoleAttribute) ?? ""
        if HandsKeys.split(key).base == "Enter", ["AXTextField", "AXComboBox", "AXSearchField"].contains(role) { return nil }
        let selected = HandsAX.string(element, kAXSelectedTextAttribute) ?? ""
        guard !selected.isEmpty || (Self.selectionRange(element)?.length ?? 0) > 0 else { return nil }
        if let selection, CFEqual(selection.element, element), selection.range == Self.selectedRange(element) { return nil }
        let place = HandsAX.node(element).map(Self.describe) ?? "the focused field"
        return ("would_replace_selection", "The plan did not select the text in \(place). This input would replace it.")
    }

    /// Closes an open menu on purpose: AXCancel, else Escape sent to the app. Waits briefly until it is gone.
    private func closeMenu(_ menu: AXUIElement, bound: Bound, stillOwned: () -> Bool = { true }) {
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
    private func reopenAndChoose(_ item: String, bound: Bound, opener: MenuOpener, pace: String, settle: HandsSettle) -> Outcome {
        let changed = { (detail: String) in Outcome(status: "failed", stop: "target_changed", detail: detail) }
        let menusBefore = Self.onOwner(bound.pid) { visibleMenuCandidates(bound) }
        let quiet = Self.settleQuiet(pace: pace)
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
                return axDone(AXUIElementPerformAction(found.element, action as CFString)) ? Outcome() : Outcome(status: "failed")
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
        guard let pressed = Self.onOwner(bound.pid, { () -> Bool? in
            guard gate.isRunning else { return nil }
            return axDone(AXUIElementPerformAction(chosen.element, kAXPressAction as CFString))
        }) else { return Outcome(status: "not_run", interrupted: true) }
        Self.onOwner(bound.pid) { settle.wait(quiet: quiet) }
        let after = Self.onOwner(bound.pid) { HandsObserved.read(pid: bound.pid, window: bound.window) }
        guard pressed || Self.onOwner(bound.pid, { HandsAX.isGone(chosen.element) }) else { return Outcome(status: "failed", stop: "step_failed") }
        var out = Outcome.read(HandsObserved.evidence(before: before, after: after), otherwise: "unverified")
        out.hit = ["role": "menuitem", "name": HandsAX.cap(chosen.name)]
        return out
    }

    /// Ask-first apps need the person's Allow in the pill, once per session. Nil when the plan may go on.
    /// `opened`: an app the plan brought in, which the hub never classified, so the policy's ask list counts
    /// too (for the app a plan starts in, the hub already asks at every step).
    enum AppAnswer { case allowed, granted(Int64), paused, refused(status: String, reason: String) }

    private func needsAllow(_ app: String, bundle: String, opened: Bool, preview: Bool = false) -> Bool {
        let askList = opened ? policy["ask_apps"] as? [String] ?? [] : []
        let (allowed, decided, external) = stateLock.withLock { (allowedApps.contains(bundle), decidedApps.contains(bundle), runApproval == "external") }
        if HandsGuard.askFirst(bundle: bundle) { return !allowed }
        guard HandsRules.appMatches(app, askList) || HandsRules.appMatches(bundle, askList) else { return false }
        // Under external approval only this plan's decision counts, never an Allow cached from another plan.
        if preview { return policy.string("approval") == "external" || !allowed }
        return external ? !decided : !(allowed || decided)
    }

    /// `.paused`: a Pause landed while asking. Nothing was decided; the caller asks again after Resume.
    private func allowApp(_ app: String, bundle: String, planId: String, step: Int, verb: String, intent: String,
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

    /// http and https only, and never a browser's own pages. The hub checked this; the executor checks again.
    static func openable(_ raw: String) -> Bool {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host?.isEmpty == false else { return false }
        return !HandsRules.blockedUrlPrefixes.contains { raw.lowercased().hasPrefix($0) }
    }

    /// A wait with no window: time only, and the gate checked as it passes.
    private func pause(ms: Int) -> Outcome {
        let end = Date().addingTimeInterval(Double(min(ms, 10_000)) / 1000)
        while Date() < end {
            guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
            Thread.sleep(forTimeInterval: max(0, min(0.02, end.timeIntervalSinceNow)))
        }
        return Outcome()
    }

    /// Opens a URL in the default browser, or launches or switches to an app, then finds the window that came
    /// forward for the rest of the plan (none, if no window Foveo may use came).
    /// `window`: nil when nothing was dispatched (the plan keeps its window), .some(nil) when the open went
    /// out but no window Foveo may use came forward.
    private func open(_ step: JSONObject, app: HandsApps.Found?, checkApproval: () -> Outcome?) -> (outcome: Outcome, window: Bound??) {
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
        var found: (bound: Bound, confirmed: Bool)?
        do {
            found = try frontWindow(of: pids, before: before, timeout: wasRunning ? 1.5 : 6)
            if found == nil, wasRunning, let app, gate.isRunning, !gate.recentInput {
                // Prefer an existing document on a different desktop to creating
                // another one. Do not guess between multiple hidden documents.
                let existing = allWindows().filter { pids.contains($0.pid) }
                if existing.count == 1, let only = existing.first, !only.onScreen {
                    let target = try bind("window:\(only.id)", bringForward: true, allowed: { [gate] in gate.isRunning && !gate.recentInput })
                    guard isFront(ReturnWindow(target)) else { throw Failure(code: "focus_elsewhere") }
                    found = (target, true)
                } else if existing.isEmpty, case .success(let more) = opener.reopen(app) {
                    found = try frontWindow(of: pids.union(more), before: before, timeout: 4.5)
                } else if !existing.isEmpty {
                    throw Failure(code: existing.contains(where: \.onScreen) ? "no_window" : "window_not_visible")
                }
            }
        } catch {
            return (Outcome(status: "failed", stop: (error as? Failure)?.code ?? "step_failed"), .some(nil))
        }
        if let window = found?.bound {
            stateLock.withLock {
                openedFresh[window.pid] = app != nil && !wasRunning
                openedBefore = existing
            }
        }
        return (Outcome(effect: found?.confirmed == true ? "confirmed" : "unverified"), .some(found?.bound))
    }

    /// Every window those processes have, wherever it is (another Space, minimized, hidden), so one that merely
    /// comes on screen is never taken for a new one. The title where Accessibility can read it (Quartz may
    /// withhold it), nil where it cannot: a change there can never be confirmed.
    private func titles(of pids: Set<pid_t>) -> [CGWindowID: String?] {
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

    /// Prefer a browser window with a real tab strip or page to a transient
    /// panel. Never choose past a modal prompt or operate on its controls.
    private func openCandidates(_ pids: Set<pid_t>) throws -> [HandsWindows.Info] {
        let visible = HandsWindows.list().filter { $0.onScreen && pids.contains($0.pid) }
        var pages = [HandsWindows.Info](), other = [HandsWindows.Info]()
        for info in visible {
            guard gate.isRunning, !gate.recentInput else { break }
            guard HandsGuard.stop(pid: info.pid, window: info.id, title: info.title, chromeHands: chromeHands) == nil else { continue }
            let browser = Self.webBrowsers.contains(HandsWindows.bundleID(info.pid))
            if browser { wake(info.pid) }
            enum Candidate { case unavailable, modal, panel, document, tabs, page }
            let kind: Candidate = Self.onOwner(info.pid) {
                guard let element = HandsWindows.element(for: info.id, pid: info.pid) else { return .unavailable }
                let role = HandsAX.string(element, kAXSubroleAttribute) ?? ""
                if HandsAX.attribute(element, kAXModalAttribute) as? Bool == true || role == "AXSystemDialog" ||
                    !HandsWindows.sheetElements(of: element).isEmpty { return .modal }
                if HandsWindows.paletteSubroles.contains(role) || (browser && role == "AXDialog") { return .panel }
                guard browser else { return .document }
                var tabs = false, page = false
                HandsAX.walk(element, budget: 0.12, maxNodes: 800) { node, _, _ in
                    if node.axRole == "AXWebArea" { page = true; return false }
                    if node.role == "tablist" || node.role == "tab" { tabs = true }
                    return !tabs
                }
                return tabs ? .tabs : page ? .page : .panel
            }
            if kind == .modal { throw Failure(code: "dialog") }
            if kind == .tabs { pages.append(info) }
            if kind == .page || kind == .document { other.append(info) }
            if !pages.isEmpty { break }
        }
        return pages + other
    }

    /// For an app open, prefer the focused document. A floating panel or the
    /// previous key window can still lead the window server's stacking order.
    /// URL opens instead need evidence of a new window or changed title.
    private func frontWindow(of pids: Set<pid_t>, before: [CGWindowID: String?]?, timeout: TimeInterval) throws -> (bound: Bound, confirmed: Bool)? {
        let end = Date().addingTimeInterval(timeout)
        var fallback: Bound?
        while gate.isRunning && !gate.recentInput {
            let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
            var candidates = try openCandidates(pids)
            var focused: AXUIElement?
            let openedPID = frontmost.flatMap { pids.contains($0) ? $0 : nil } ?? (pids.count == 1 ? pids.first : nil)
            if before == nil, let pid = openedPID {
                let active = Self.onOwner(pid) {
                    HandsAX.focusedWindow(pid: pid).flatMap { element in
                        HandsAX.windowID(element).map { (id: $0, element: element) }
                    }
                }
                if let active, let match = candidates.first(where: { $0.pid == pid && $0.id == active.id }) {
                    candidates = [match]
                    focused = active.element
                }
            }
            for info in candidates {
                guard let bound = try? bind("window:\(info.id)", bringForward: false) else { continue }
                if let focused {
                    // Do not keep a stale fallback if focus changed during binding.
                    guard CFEqual(focused, bound.window), Self.onOwner(bound.pid, {
                        HandsAX.focusedWindow(pid: bound.pid).map { CFEqual($0, focused) } == true
                    }) else { continue }
                }
                fallback = fallback ?? bound
                let confirmed: Bool
                if let before {
                    // New since the open, or a window whose known title changed. A window that existed with
                    // no readable title stays unconfirmed.
                    let now: String? = Self.onOwner(bound.pid) { HandsAX.string(bound.window, kAXTitleAttribute) }
                    let front = frontmost == bound.pid
                    switch before[info.id] {
                    case .none: confirmed = front
                    case .some(.none): confirmed = false
                    case .some(.some(let title)): confirmed = front && now != nil && now != title
                    }
                } else {
                    confirmed = frontmost == bound.pid && (focused != nil || candidates.count == 1)
                }
                if confirmed { return (bound, true) }
            }
            if Date() >= end { break }
            Thread.sleep(forTimeInterval: 0.1)
            fallback = nil
        }
        return fallback.map { ($0, false) }
    }

    /// A new document window of the same app that came up within about a second of `closed` going away, if
    /// Foveo may use it. Never another app's window, and never one that was already there.
    private func replacement(for closed: Bound, before: Set<CGWindowID>, timeout: TimeInterval = 1.0) -> Bound? {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            let fresh = HandsWindows.list().filter { $0.pid == closed.pid && $0.onScreen && !before.contains($0.id) && $0.id != closed.id }
            // Asked of Accessibility for each new window: a lone titled palette would otherwise pass for a document.
            let subroles = fresh.isEmpty ? [:] : Self.onOwner(closed.pid) { HandsWindows.subroles(closed.pid) }
            for info in fresh where HandsWindows.documentSubroles.contains(subroles[info.id] ?? "") {
                if let bound = try? bind("window:\(info.id)", bringForward: false) { return bound }
            }
            guard gate.isRunning else { return nil }
            Thread.sleep(forTimeInterval: 0.05)
        } while Date() < end
        return nil
    }

    /// The window's frame in global display points (top-left origin, as CGEvent uses), while it is on screen.
    private func windowFrame(_ bound: Bound) -> CGRect? {
        HandsWindows.list().first { $0.id == bound.id && $0.pid == bound.pid && $0.onScreen }?.bounds
    }

    /// AX frames are top-left origin; windows are placed bottom-left. Same display arrangement.
    static func cocoa(_ frame: CGRect) -> CGRect {
        let height = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: frame.minX, y: height - frame.maxY, width: frame.width, height: frame.height)
    }

    private func gone(_ bound: Bound) -> Bool { Self.onOwner(bound.pid) { HandsAX.isGone(bound.window) } }

    /// A closed panel can still be cached by the window server. Check both identities.
    private func closed(_ bound: Bound) -> Bool {
        if HandsWindows.list().contains(where: { $0.id == bound.id && $0.pid == bound.pid && $0.onScreen }) { return false }
        guard let present = HandsWindows.presence(bound.id, pid: bound.pid) else { return false }
        if !present { return true }
        // A reusable panel may be ordered out but still have a WindowServer record.
        // A minimized or stalled window must not count as a successful close.
        return Self.onOwner(bound.pid) {
            guard let windows = HandsWindows.respondingWindows(bound.pid) else { return false }
            return !windows.contains { CFEqual($0, bound.window) || HandsAX.windowID($0) == bound.id }
        }
    }

    /// A step meant to close its window: an app closes it a moment after the key or press lands.
    private func closes(_ bound: Bound, within seconds: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, gate.isRunning {
            Thread.sleep(forTimeInterval: 0.05)
            if closed(bound) { return true }
        }
        return false
    }

    private func modalCount(_ bound: Bound) -> Int { Self.onOwner(bound.pid) { modalCountNow(bound) } }

    private func modalCountNow(_ bound: Bound) -> Int {
        let sheets = (HandsAX.attribute(bound.window, "AXSheets") as? [AXUIElement])?.count ?? 0
        let app = AXUIElementCreateApplication(bound.pid)
        HandsAX.setTimeout(app)
        let dialogs = (HandsAX.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).filter {
            let subrole = HandsAX.string($0, kAXSubroleAttribute) ?? ""
            return subrole == "AXDialog" || subrole == "AXSystemDialog"
        }.count
        return sheets + dialogs
    }

    // MARK: Checks

    /// Read every 100 ms until the check holds or within_ms (3 s by default, at most 10 s) runs out; a Stop or
    /// Pause ends it at once. Off the owner thread: each reading hops there.
    private func check(_ expect: JSONObject, node: HandsNode?, bound: Bound) -> String? { checking(expect, node: node, bound: bound).failed }

    /// The check as `check` reads it, and whether it ended early because the plan was paused or stopped (so a
    /// Resume that lands right after is never mistaken for the check's answer).
    private func checking(_ expect: JSONObject, node: HandsNode?, bound: Bound) -> (failed: String?, interrupted: Bool) {
        let within = Double(min(max(expect["within_ms"] as? Int ?? 3000, 0), 10_000)) / 1000
        return Self.poll(within: within, observe: { let now = gate.observe(); return (now.state == .running, now.pauses) }) {
            Self.onOwner(bound.pid, { checkNow(expect, node: node, bound: bound) })
        }
    }

    /// Read until `read` returns nil (the check holds) or `within` seconds run out. A check still false when
    /// any Pause came while it ran (even one Resumed already, or one that let the budget run out) or the plan
    /// stopped is `interrupted`, never a failed check. `observe` reads the gate's state and its Pause and Resume
    /// count in one step, so no Pause can slip between two reads.
    static func poll(within: TimeInterval, observe: () -> (running: Bool, pauses: Int64),
                     sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                     read: () -> String?) -> (failed: String?, interrupted: Bool) {
        let end = Date().addingTimeInterval(within)
        let before = observe().pauses
        // One read of both: the gate changes its state and its count in the same atomic step.
        func interrupted() -> Bool {
            let now = observe()
            return now.pauses != before || !now.running
        }
        while true {
            guard let failed = read() else { return (nil, false) }
            guard !interrupted() else { return (failed, true) }
            let left = end.timeIntervalSinceNow
            guard left > 0 else { return (failed, false) }
            // Never past the budget: the last reading starts before it runs out.
            sleep(min(0.1, left))
            guard Date() < end else { return (failed, interrupted()) }
        }
    }

    /// The window's page, if it shows one: the first AXWebArea under it.
    static func webArea(_ window: AXUIElement) -> AXUIElement? {
        var found: AXUIElement?
        HandsAX.walk(window, budget: 0.1, maxNodes: 800) { node, _, _ in
            if node.axRole == "AXWebArea" { found = node.element }
            return found == nil
        }
        return found
    }

    private func checkNow(_ expect: JSONObject, node: HandsNode?, bound: Bound) -> String? {
        let unreadable = "Foveo could not read the whole window (or the scope is gone), so it cannot tell."
        if let visible = expect["visible"] as? JSONObject {
            switch presenceNow(visible, bound) {
            case .present: break
            case .absent: return "Expected a matching control to be visible."
            case .unknown: return "Expected a matching control to be visible. \(unreadable)"
            }
        }
        if let gone = expect["gone"] as? JSONObject {
            switch presenceNow(gone, bound) {
            case .absent: break
            case .present: return "Expected a matching control to be gone."
            case .unknown: return "Expected a matching control to be gone. \(unreadable)"
            }
        }
        let mode = HandsText.Mode(expect["match"])
        // A check must name something to check: a match or a time limit alone holds nothing.
        guard ["visible", "gone", "text", "url", "value"].contains(where: { expect[$0] != nil }) else {
            return "The check names nothing to check (visible, gone, text, url or value)."
        }
        if let text = expect["text"] as? String {
            var found = false
            let cut = HandsAX.walk(bound.window, budget: 0.4) { node, _, _ in
                if HandsText.matches(node.name, text, mode: mode) || HandsText.matches(node.valueText ?? "", text, mode: mode) { found = true }
                return !found
            }
            if !found { return cut ? "The window does not show that text as far as Foveo could read. \(unreadable)" : "The window does not show that text." }
        }
        if let url = expect["url"] as? String {
            // A page still loading is not at its address yet.
            let page = Self.webArea(bound.window)
            if let page, (HandsAX.attribute(page, "AXLoaded") as? Bool) == false { return "The page is still loading." }
            let document = HandsAX.string(bound.window, "AXDocument") ?? (HandsAX.attribute(bound.window, "AXURL") as? URL)?.absoluteString
                ?? page.flatMap { (HandsAX.attribute($0, "AXURL") as? URL)?.absoluteString } ?? ""
            let at = expect["match"] == nil ? document.contains(url) : HandsText.matches(document, url, mode: mode)
            if !at { return "The window's document is not at that address." }
        }
        if let value = expect["value"] as? String {
            // The control named in the check, else the step's own: never whatever happens to have focus.
            var element = node?.element
            if let target = expect["target"] as? JSONObject {
                switch resolveNow(target, in: bound) {
                case .node(let found, _): element = found.element
                case .failed(let reason, _): return reason == "ambiguous_target" ? "Two or more controls match the check's target." : "The check's target is not in the window."
                }
            }
            guard let element else { return "expect.value needs a target." }
            // An unreadable value is never taken for an empty one.
            guard let current = Self.readBack(element) else { return "Foveo could not read the value." }
            if !HandsText.matches(current, value, mode: mode) {
                let comparison = mode == .exact ? "normalized exact" : mode.rawValue
                return "The value (\(current.count) characters) does not match what was expected (\(comparison) \(value.count) characters)."
            }
        }
        return nil
    }

    /// A text field's whole value as it reads now: AXValue, or, where a web field leaves that empty, its
    /// characters read by range. Nil when neither can be read.
    static func readBack(_ element: AXUIElement) -> String? {
        guard let node = HandsAX.node(element), !node.secure else { return nil }
        let value = node.value as? String ?? HandsAX.string(element, kAXValueAttribute)
        if let value, !value.isEmpty { return value }
        if let count = (HandsAX.attribute(element, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue, count > 0 {
            var range = CFRange(location: 0, length: count)
            if let wanted = AXValueCreate(.cfRange, &range) {
                var text: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, wanted, &text) == .success,
                   let string = text as? String { return string }
            }
            // It says it holds characters, and they could not be read: not empty, unknown.
            return nil
        }
        return value
    }

    // MARK: Actions

    private func actions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return names as? [String] ?? []
    }

    private func settable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var result = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, attribute as CFString, &result) == .success && result.boolValue
    }

    private func axDone(_ error: AXError) -> Bool { error == .success || error == .cannotComplete }

    private func perform(_ step: JSONObject, node: HandsNode?, destination: KeyboardDestination?, bound: Bound, pace: String,
                         settle: HandsSettle, checkApproval: () -> Outcome?, approvedButton: ApprovedButton? = nil) -> Outcome {
        let settleTime = Self.settleQuiet(pace: pace)
        let verb = step.string("do")
        // A disabled control refuses; a gallery tile SwiftUI reports as disabled still selects and opens.
        if let node, node.refuses, ["press", "fill", "type", "select", "toggle", "key"].contains(verb) {
            return Outcome(status: "failed", stop: "disabled")
        }
        // An open menu can consume text as commands even when the page still
        // reports the previous editor as focused. Keep Escape available.
        if ["fill", "type", "key", "select_text", "menu"].contains(verb), step.string("key") != "Escape",
           let menu = keyboardMenu(bound) { return menu }
        if let panel = bound.panel, verb != "wait", verb != "assert" {
            guard keyboardWindow(bound), !gate.recentInput, gate.isRunning else { return focusFailure(bound) }
            if verb == "press" {
                guard panel.location == nil, let node, HandsAX.isInside(node.element, panel.sheet) else { return Outcome(status: "failed", stop: "dialog") }
            } else if verb == "key", !SavePanel.allowedKeys.contains(HandsRules.chord(step.string("key"))) {
                return Outcome(status: "failed", stop: "dialog")
            }
        }
        if let node, ["fill", "focus", "select_text"].contains(verb) {
            guard owns(node.element, in: bound) else { return focusFailure(bound) }
            if bound.panel == nil, !HandsWindows.sheetElements(of: bound.window).isEmpty { return Outcome(status: "failed", stop: "dialog") }
        }
        func revealForAction(_ node: HandsNode) -> Outcome? {
            let shown = reveal(node, in: bound, settle: settle, quiet: settleTime)
            // Scrolling can change the approved form or remove the control.
            // Report that before suggesting another scroll. Preserve takeover
            // and interruption results, and never retry the action.
            if shown.stop == "not_visible", let failure = checkApproval() { return failure }
            return shown.status == "ok" ? nil : shown
        }
        if let node, ["fill", "select_text", "focus", "type"].contains(verb), Self.inWebArea(node.element) {
            if let failure = revealForAction(node) { return failure }
            guard gate.isRunning, let fresh = HandsAX.node(node.element), fresh.fingerprint == node.fingerprint,
                  !fresh.secure, !fresh.refuses else { return Outcome(status: "failed", stop: "target_changed") }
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
            let result = AXUIElementPerformAction(current.element, kAXPressAction as CFString)
            settle.wait(quiet: settleTime)
            guard result == .success else {
                return Outcome(status: "failed", stop: result == .cannotComplete ? "app_not_responding" : "target_changed",
                               detail: "Check the command's effect before trying it again.")
            }
            if menuTier(step, in: bound) == "write" { return layoutResult(step, in: bound) }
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
                    } else if !axDone(AXUIElementPerformAction(current.element, kAXPressAction as CFString)) {
                        return Outcome(status: "failed", stop: "step_failed")
                    }
                    settle.wait(quiet: settleTime)
                    return currentChoice(node, in: bound)?.checked == true
                        ? Outcome(effect: "confirmed", evidence: "checked_changed") : Outcome(effect: "sent")
                }
                return perform(["do": "toggle", "on": true], node: node, destination: nil, bound: bound, pace: pace, settle: settle, checkApproval: checkApproval)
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
                    } else if settable(item.row, kAXSelectedAttribute) {
                        AXUIElementSetAttributeValue(item.row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                    } else {
                        let attempt = click(node, bound: bound, settle: settle, quiet: settleTime, webPauses: nil)
                        guard attempt.status == "ok" else { return attempt }
                    }
                    settle.wait(quiet: settleTime)
                }
                guard item.selected(in: bound), keyboardWindow(bound) else {
                    return Outcome(status: "failed", effect: "unverified", stop: "target_changed",
                                   detail: "Finder did not confirm the requested selection. No shortcut followed.")
                }
                return Outcome(effect: "confirmed", evidence: "selection_changed")
            }
            if let approvedButton {
                if let failure = checkApproval() { return failure }
                node = approvedButton.current
            }
            let web = approvedButton != nil || Self.inWebArea(node.element)
            let pauses = gate.observe().pauses
            if web {
                if let failure = revealForAction(node) { return failure }
                if let approvedButton, HandsAX.isGone(node.element) {
                    if let failure = checkApproval() { return failure }
                    node = approvedButton.current
                }
                guard let fresh = HandsAX.node(node.element), fresh.fingerprint == node.fingerprint,
                      !fresh.secure, !fresh.refuses, gate.observe().pauses == pauses else {
                    return Outcome(status: "failed", stop: "target_changed")
                }
                node = fresh
            }
            if actions(node.element).contains(kAXPressAction as String) {
                let before = HandsObserved.read(pid: bound.pid, window: bound.window)
                let hit = !web || pageHit(node, bound: bound, system: false)
                let input = gate.inputStamp
                if let failure = checkApproval() { return failure }
                if let fresh = approvedButton?.current, !CFEqual(node.element, fresh.element) {
                    // A hit on the old button cannot authorize its replacement.
                    guard pageHit(fresh, bound: bound, system: false) else { return Outcome(status: "failed", stop: "target_changed") }
                    guard gate.inputStamp == input else { return Outcome(status: "failed", stop: "input_during_approval") }
                    node = fresh
                } else if !hit {
                    return Outcome(status: "failed", stop: "target_changed",
                                   detail: "The page no longer reports the same control at the press point. Nothing was pressed.")
                }
                guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
                if gate.observe().pauses != pauses { return Outcome(status: "failed", stop: "target_changed") }
                if web, ["checkbox", "switch"].contains(node.role) {
                    return changeChoice(node, to: node.checked.map { !$0 }, in: bound, settle: settle, quiet: settleTime, checkApproval: checkApproval)
                }
                let pressed = axDone(AXUIElementPerformAction(node.element, kAXPressAction as CFString))
                settle.wait(quiet: settleTime)
                // A button that takes itself away (New Board, a sheet's Done) can report the press as failed
                // because it was gone before the answer came: the view moving on is the proof it worked.
                // Anything else counts only when it was read both times: a failed read is not a change, and an
                // Accessibility notification alone is not proof.
                // A web view replacing its button on a timer proves nothing
                // about the press. Look for an independently observable change.
                let gone = HandsAX.isGone(bound.window) || (!web && HandsAX.isGone(node.element))
                let evidence = gone ? "element_gone" : HandsObserved.evidence(
                    before: before, after: HandsObserved.read(pid: bound.pid, window: bound.window),
                    includeFocus: !web || node.role != "button")
                guard pressed || evidence != nil || settle.changed else { return Outcome(status: "failed", stop: "step_failed") }
                if let panel = bound.panel, CFEqual(panel.save, node.element) || CFEqual(panel.cancel, node.element) {
                    if CFEqual(panel.cancel, node.element), panel.dismissed(bound) {
                        return Outcome(effect: "confirmed", evidence: "window_closed")
                    }
                    return Outcome(effect: "sent", verification: "dispatch_only")
                }
                return Outcome.read(evidence, otherwise: "unverified")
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
                typed.focus = focusedBefore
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
            let dismissing = key == "Escape" ? focusedPageMenu(focusedBefore, in: bound) : nil
            let chord = HandsRules.chord(key)
            let openingTab = chord == HandsRules.chord("Meta+t")
            let tabKey = Self.webBrowsers.contains(bound.bundle) && (openingTab || chord == HandsRules.chord("Meta+w"))
            var tabsBefore: BrowserTabs?
            if tabKey {
                // Safari can attach its first tab group after activation.
                // Wait only for observation, never repeat a shortcut.
                let deadline = ProcessInfo.processInfo.systemUptime + 0.5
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
            if HandsKeys.split(key).base == "Enter", destination.row != Self.selectedRow(focusedBefore) {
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
                _ = AXUIElementPerformAction(panel.cancel, kAXPressAction as CFString)
                settle.wait(quiet: settleTime)
                return panel.dismissed(bound)
                    ? Outcome(effect: "confirmed", evidence: "window_closed")
                    : Outcome(effect: "sent", verification: "dispatch_only")
            }
            // AppKit routes both opening Go to Folder and accepting its path
            // through the front responder chain. Never use this for text or
            // Return in the parent Save sheet. Do not retry via another route.
            var recipient: pid_t? = bound.pid
            if let panel = bound.panel, panel.routesFolderKey(key) {
                guard let mark = destination.panelShortcut, keyboardWindow(bound),
                      HandsAX.openMenus(pid: bound.pid).isEmpty, menuWatch.menus(pid: bound.pid).isEmpty else {
                    return focusFailure(bound)
                }
                if panel.location != nil {
                    guard let path = mark.folder, let now = Self.readBack(panel.field),
                          now.utf8.elementsEqual(path.utf8), Self.selectedRange(panel.field) == destination.range else {
                        return focusFailure(bound, "The folder path or selection changed. Nothing was sent.")
                    }
                }
                guard HandsAX.focusedWindow(pid: bound.pid).map({ CFEqual($0, panel.location ?? panel.sheet) }) == true,
                      HandsAX.focusedElement(pid: bound.pid).map({ CFEqual($0, panel.field) }) == true,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == bound.pid,
                      takeover.isActive, !HandsGuard.secureInputOn,
                      gate.inputStamp == mark.input, gate.observe().pauses == mark.pauses,
                      gate.isRunning, !gate.recentInput else { return focusFailure(bound) }
                recipient = nil
            }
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
            if let mark = destination.panelShortcut, HandsRules.chord(key) == SavePanel.goToFolder {
                observeFolderPicker(bound, input: mark.input, pauses: mark.pauses, settle: settle)
            }
            if tabKey {
                return tabResult(bound, opening: openingTab, before: tabsBefore, previous: focusedBefore)
            }
            // Confirmed only by a change Foveo can read; a key on a canvas is honestly just sent.
            var after = HandsObserved.read(pid: bound.pid, window: bound.window)
            if bound.bundle == "com.apple.finder", HandsRules.chord(key) == HandsRules.chord("Meta+d") {
                return Outcome(effect: "sent", verification: "dispatch_only")
            }
            if bound.panel != nil, key == "Enter" || HandsRules.chord(key) == SavePanel.goToFolder {
                return Outcome(effect: "sent", verification: "dispatch_only")
            }
            if let panel = bound.panel, key == "Escape" {
                return panel.dismissed(bound) ? Outcome(effect: "confirmed", evidence: "window_closed")
                    : Outcome(effect: "sent", verification: "dispatch_only")
            }
            if key == "Enter", let item = destination.item { return beginRename(item, in: bound) }
            if bound.bundle == "com.apple.finder", ["Enter", "Escape"].contains(key), field.role == "textbox" {
                stateLock.withLock { finderEditor = nil }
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
            // Neither a changed title nor a new responder proves persistence on disk.
            let save = HandsRules.chord(key) == HandsRules.chord("Meta+s")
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
            if HandsObserved.removedText(before: before, after: after, key: key, replacing: replaced) || fieldGone {
                let lost = fieldGone ? "removed the text field it typed in" : "took \((before.valueCount ?? 0) - (after.valueCount ?? 0)) characters out of the text"
                return Outcome(status: "failed", effect: "removed_text", stop: "removed_text",
                               detail: "\(key) \(lost). Undo may bring it back.", interrupted: !gate.isRunning)
            }
            if CFEqual(nextFocus, focusedBefore) { after.selection = Self.selectedRange(nextFocus) }
            var out = save || toolbarReturn ? Outcome(effect: "sent", verification: "dispatch_only")
                : Outcome.read(HandsObserved.evidence(before: before, after: after), interrupted: !gate.isRunning)
            // Do not adopt another document (or another selection) as the next key's destination.
            // Tab and Return can intentionally move focus within this same window.
            let navigation = ["Tab", "Enter", "Escape"].contains(HandsKeys.split(key).base)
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
            return scroll(by, in: node?.element ?? bound.window, settle: settle, quiet: settleTime)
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
            var focused = Outcome.read(keyboardFocus(bound, matching: node.element) != nil ? "focus_changed" : nil, otherwise: "unverified")
            focused.focus = node.element
            return focused
        case "wait":
            let limit = Double(min(step["ms"] as? Int ?? 10_000, 10_000)) / 1000
            let end = Date().addingTimeInterval(limit)
            let until = step["until"] as? JSONObject, gone = step["gone"] as? JSONObject
            while Date() < end {
                guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
                if let until, presence(until, bound) == .present { return Outcome() }
                if let gone, presence(gone, bound) == .absent { return Outcome() }
                Thread.sleep(forTimeInterval: until == nil && gone == nil ? 0.02 : 0.1)
            }
            // A wait and a check act on nothing: ok says it held, and there is no effect to report.
            return until == nil && gone == nil ? Outcome() : Outcome(status: "failed", stop: "wait_timeout")
        case "assert":
            let checked = checking(step["expect"] as? JSONObject ?? [:], node: node, bound: bound)
            if let failed = checked.failed {
                // A Pause or Stop while it was still false: not a failed check.
                if checked.interrupted { return Outcome(status: "not_run", interrupted: true) }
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

    /// The UTF-16 range of the occurrence-th place `text` appears in `value`, case and width aside. Nil when it does not.
    static func occurrence(of text: String, in value: String, _ occurrence: Int) -> NSRange? {
        guard !text.isEmpty, occurrence >= 1 else { return nil }
        let haystack = value as NSString
        var from = 0
        for count in 1...occurrence {
            let found = haystack.range(of: text, options: [.caseInsensitive, .widthInsensitive], range: NSRange(location: from, length: haystack.length - from))
            guard found.location != NSNotFound else { return nil }
            if count == occurrence { return found }
            from = found.location + max(found.length, 1)
        }
        return nil
    }

    /// A formatter can turn "abc" into "ABC". Only a complete, explicit value
    /// for this editor can verify that result. General checks still run afterwards.
    private func expectedEdit(_ step: JSONObject, editor: AXUIElement, bound: Bound) -> String? {
        guard let check = step["expect"] as? JSONObject, check.string("match") != "regex",
              let value = check["value"] as? String, !value.isEmpty else { return nil }
        if let target = check["target"] as? JSONObject {
            guard case .node(let named, _) = resolveNow(target, in: bound), CFEqual(named.element, editor) else { return nil }
        }
        return value
    }

    private func verifiedEdit(_ after: String?, expected: String, before: String?, formatted: String?) -> Bool {
        if HandsText.exact(after, expected) { return true }
        guard let before, let after, let formatted else { return false }
        return after != before && after == formatted
    }

    /// Web content and remote panels can publish text after their last input notification.
    /// Observe only the original field and editor, without replaying any input.
    private func settledEdit(_ field: AXUIElement, editor: AXUIElement, bound: Bound, settle: HandsSettle,
                                expected: String, before: String?, formatted: String?) -> String? {
        let pauses = gate.observe().pauses
        let end = ProcessInfo.processInfo.systemUptime + 0.5
        repeat {
            guard gate.observe().pauses == pauses, owns(field, in: bound), readyForInput(editor, bound),
                  let current = HandsAX.node(field), !current.secure, !current.refuses else { return nil }
            let value = Self.readBack(field)
            if verifiedEdit(value, expected: expected, before: before, formatted: formatted) {
                guard readyForInput(editor, bound), gate.observe().pauses == pauses else { return nil }
                return value
            }
            settle.wait(quiet: 0.02, cap: 0.04)
        } while ProcessInfo.processInfo.systemUptime < end
        return nil
    }

    /// AX focus and selection changes can arrive in a later renderer update.
    /// Only observe during this wait. Never refocus or reselect after takeover.
    private func awaitFocus(_ element: AXUIElement, bound: Bound, settle: HandsSettle) -> AXUIElement? {
        let pauses = gate.observe().pauses
        let end = ProcessInfo.processInfo.systemUptime + 0.4
        while gate.isRunning, gate.observe().pauses == pauses {
            if let focused = keyboardFocus(bound, matching: element) { return focused }
            guard ProcessInfo.processInfo.systemUptime < end, keyboardWindow(bound),
                  owns(element, in: bound), Self.inWebArea(element) else { return nil }
            settle.wait(quiet: 0.02, cap: 0.04)
        }
        return nil
    }

    private func selectionSettled(_ wanted: String, in element: AXUIElement, editor: AXUIElement,
                                  bound: Bound, settle: HandsSettle) -> Bool {
        let pauses = gate.observe().pauses
        let end = ProcessInfo.processInfo.systemUptime + 0.45
        while gate.isRunning, gate.observe().pauses == pauses, readyForInput(editor, bound), owns(element, in: bound) {
            if Self.selectedRange(element) == wanted { return true }
            guard ProcessInfo.processInfo.systemUptime < end else { break }
            settle.wait(quiet: 0.02, cap: 0.04)
        }
        return false
    }

    /// Selects text in a field through Accessibility: AXSelectedTextRange, confirmed by reading AXSelectedText back.
    /// A web field whose value Accessibility cannot read is not_supported: a pointer drag selects there.
    private func selectText(_ step: JSONObject, in node: HandsNode, bound: Bound, settle: HandsSettle, quiet: TimeInterval) -> Outcome {
        if node.secure { return Outcome(status: "not_run", stop: "secure_field") }
        let unsupported = Outcome(status: "failed", stop: "not_supported",
                                  detail: "Foveo cannot read or select the text of \(Self.describe(node)) through Accessibility. Use click_at and drag over the text instead.")
        // A one-line field takes a selection only while it is being edited: focus first.
        AXUIElementSetAttributeValue(node.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard awaitFocus(node.element, bound: bound, settle: settle) != nil else { return focusFailure(bound) }
        guard let value = Self.readBack(node.element), !value.isEmpty || step["range"] != nil,
              settable(node.element, kAXSelectedTextRangeAttribute) else { return unsupported }
        let range: NSRange
        if let wanted = step["range"] as? JSONObject, let start = wanted["start"] as? Int, let length = wanted["length"] as? Int {
            guard start + length <= (value as NSString).length else {
                return Outcome(status: "failed", stop: "not_found", detail: "The field holds \((value as NSString).length) characters.")
            }
            range = NSRange(location: start, length: length)
        } else {
            let occurrence = step["occurrence"] as? Int ?? 1
            guard let found = Self.occurrence(of: step.string("text"), in: value, occurrence) else {
                return Outcome(status: "failed", stop: "not_found", detail: "That text is not in the field\(occurrence > 1 ? " \(occurrence) times" : "").")
            }
            range = found
        }
        var wanted = CFRange(location: range.location, length: range.length)
        if let failure = inputBlocker(node.element, bound) { return failure }
        guard let axRange = AXValueCreate(.cfRange, &wanted),
              axDone(AXUIElementSetAttributeValue(node.element, kAXSelectedTextRangeAttribute as CFString, axRange)) else {
            return Outcome(status: "failed", stop: "step_failed", detail: "The field did not take the selection.")
        }
        settle.wait(quiet: quiet)
        let expected = (value as NSString).substring(with: range)
        // The range asked for, holding the text asked for: an earlier selection of the same words is not it.
        let kept = selectionSettled("\(range.location):\(range.length)", in: node.element, editor: node.element,
                                    bound: bound, settle: settle) && Self.readBack(node.element) == value
        var out = kept && HandsAX.string(node.element, kAXSelectedTextAttribute) == expected
            ? Outcome(effect: "confirmed", evidence: "selection_changed")
            : (kept ? Outcome(effect: "unverified")
                : Outcome(status: "failed", stop: "step_failed", detail: "The field did not keep the selection."))
        out.focus = node.element
        return out
    }

    /// Fall back to keys only when the editor cannot accept a native replacement.
    /// A partially delivered string must never be replayed.
    private func postText(_ text: String, editor: AXUIElement, bound: Bound, toolbar: ToolbarEdit? = nil) -> Outcome? {
        // Web views can drop a lone LF as a keypress. Compose a line break
        // with adjacent text where possible, and use CRLF for a break alone.
        // Never send a Return command, which can submit a form.
        let multiline = text.utf8.contains(10) || text.utf8.contains(13)
        let webLines = multiline && Self.inWebArea(editor)
        if webLines, HandsAX.string(editor, kAXRoleAttribute) != "AXTextArea",
           HandsAX.attribute(editor, "AXMultiline") as? Bool != true {
            return Outcome(status: "failed", stop: "not_supported",
                           detail: "This field does not expose a multiline editor. No text was sent.")
        }
        var progress = toolbar
        var started = false
        let chunks = HandsSynthetic.chunks(text)
        var index = 0
        while index < chunks.count {
            var units = chunks[index]
            index += 1
            if webLines, units == [10] || units == [13] || units == [13, 10] {
                if index < chunks.count, chunks[index].count == 1, chunks[index][0] >= 32 {
                    units = [10] + chunks[index]
                    index += 1
                } else {
                    units = [13, 10]
                }
            }
            guard gate.isRunning else { return Outcome(status: "unknown", interrupted: true) }
            guard let down = synthetic.unicode(units, down: true), let up = synthetic.unicode(units, down: false) else {
                return Outcome(status: "failed", stop: "fill_unverified")
            }
            var sent = [UniChar](repeating: 0, count: units.count), count = 0
            down.keyboardGetUnicodeString(maxStringLength: sent.count, actualStringLength: &count, unicodeString: &sent)
            guard count == units.count, sent == units else { return Outcome(status: "failed", stop: "fill_unverified") }
            if let failure = inputBlocker(editor, bound, partial: started, toolbar: progress) { return failure }
            post(down, pid: bound.pid)
            post(up, pid: bound.pid)
            progress?.written += units.count
            started = true
            Thread.sleep(forTimeInterval: 0.002)
        }
        return nil
    }

    private func insert(_ text: String, into field: HandsNode, bound: Bound, settle: HandsSettle, quiet: TimeInterval,
                        formatted: String?) -> Outcome {
        let element = field.element
        // One selection replacement, in the app's own undo history. Never repeat a write the app accepted.
        let before = Self.readBack(element)
        let selection = Self.selectionRange(element)
        let initialRange = selection.map { "\($0.location):\($0.length)" }
        var expected: String?
        if let before, let range = selection, range.location >= 0, range.length >= 0,
           range.location <= before.utf16.count, range.length <= before.utf16.count - range.location {
            expected = (before as NSString).replacingCharacters(in: NSRange(location: range.location, length: range.length), with: text)
        }
        // Browser editors can display an AXSelectedText edit without
        // running their input handlers. Choose keys up front, as with fill.
        let toolbar = Self.browserToolbar(field, bundle: bound.bundle)
        if toolbar, text.utf8.contains(where: { $0 < 32 || $0 == 127 }) {
            return Outcome(status: "failed", stop: "not_supported", detail: "Use a separate key step for browser commands.")
        }
        let keyboardEdit = toolbar || Self.inWebArea(element)
        if keyboardEdit, expected == nil {
            return Outcome(status: "failed", stop: "fill_unverified", detail: "The insertion point is unreadable. No text was sent.")
        }
        if !keyboardEdit, settable(element, kAXSelectedTextAttribute) {
            guard Self.selectedRange(element) == initialRange, readyForInput(element, bound) else { return focusFailure(bound) }
            let write = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
            settle.wait(quiet: quiet)
            let after = Self.readBack(element)
            guard readyForInput(element, bound) else { return focusFailure(bound, "Focus changed during the edit. Check the result.") }
            if let expected, verifiedEdit(after, expected: expected, before: before, formatted: formatted) { return Outcome.read(after != before ? "value_changed" : nil) }
            if write != .attributeUnsupported || after != before {
                if expected == nil, let before, after == before + text { return Outcome.read("value_changed") }
                return Outcome(status: "failed", stop: "fill_unverified", detail: "Check the edit before continuing. Foveo did not type it a second time.")
            }
        }
        guard canPost else { return Outcome(status: "failed", stop: "not_editable") }
        if HandsGuard.secureInputOn { return Outcome(status: "not_run", stop: "secure_input") }
        guard Self.selectedRange(element) == initialRange else { return focusFailure(bound, "The selection changed before typing.") }
        if keyboardEdit, Self.readBack(element) != before { return focusFailure(bound, "The editor changed before typing.") }
        var progress: ToolbarEdit?
        if toolbar, let before, let selection, expected != nil {
            progress = ToolbarEdit(before: before, range: selection, text: text,
                                   stamp: gate.inputStamp, pauses: gate.observe().pauses)
        }
        if let stopped = postText(text, editor: element, bound: bound, toolbar: progress) { return stopped }
        settle.wait(quiet: quiet)
        progress?.written = text.utf16.count
        if let failure = inputBlocker(element, bound, partial: true, toolbar: progress) { return failure }
        if let expected {
            let after = keyboardEdit ? settledEdit(element, editor: element, bound: bound, settle: settle,
                                            expected: expected, before: before, formatted: formatted) : Self.readBack(element)
            guard verifiedEdit(after, expected: expected, before: before, formatted: formatted) else {
                return Outcome(status: "failed", stop: "fill_unverified")
            }
            return Outcome.read(after != before ? "value_changed" : nil)
        }
        // No selection range on a display. An unreadable receiver proves only dispatch.
        guard let after = Self.readBack(element) else { return before == nil ? Outcome(effect: "sent") : Outcome(status: "failed", stop: "fill_unverified") }
        guard after == text || after == (before ?? "") + text, after != before else {
            return Outcome(status: "failed", stop: "fill_unverified", detail: "The field did not confirm the complete text. Check for a partial edit before continuing.")
        }
        return Outcome.read("value_changed")
    }

    /// Only used to corroborate a transiently unreadable toolbar editor.
    /// No text or selections leave this dispatch.
    private struct ToolbarEdit {
        let before: String
        let range: CFRange
        let text: String
        let stamp: Int64
        let pauses: Int64
        var written = 0

        func matches(_ element: AXUIElement) -> Bool {
            let prefix = String(decoding: text.utf16.prefix(written), as: UTF16.self)
            let expected = (before as NSString).replacingCharacters(
                in: NSRange(location: range.location, length: range.length), with: prefix)
            guard let actual = HandsMacExecutor.readBack(element), actual.utf8.elementsEqual(expected.utf8),
                  let caret = HandsMacExecutor.selectionRange(element) else { return false }
            return caret.location == range.location + written && caret.length == 0
        }
    }

    /// Check the exact editor again at each dispatch, including every fallback chunk.
    private func inputBlocker(_ element: AXUIElement, _ bound: Bound, escape: Bool = false,
                              partial: Bool = false, toolbar: ToolbarEdit? = nil) -> Outcome? {
        func stopped(_ failure: Outcome) -> Outcome {
            guard partial else { return failure }
            var result = failure
            result.detail = (failure.detail ?? "") + " Check for a partial edit before continuing."
            result.effect = "sent"
            result.verification = "dispatch_only"
            return result
        }
        // An AX request can itself take 250 ms to time out. Start the
        // observation budget only once we know a fresh read is needed.
        var observationEnd: TimeInterval?
        repeat {
            let node = HandsAX.node(element)
            let focus = keyboardFocus(bound)
            let ready = node?.secure == false && node?.refuses == false &&
                focus.map { CFEqual(element, $0) } == true && !HandsGuard.secureInputOn
            // A notification can arrive between characters. On uncertainty,
            // consult the direct menu list too, even before the notification.
            if !escape, let menu = keyboardMenu(bound, observedOnly: ready && observationEnd == nil) {
                // Safari can publish a toolbar scroll area before its list.
                // Wait only inside this edit, with no input, until the same
                // surface is positively passive or has been destroyed.
                guard observationEnd == nil, partial, ready, let toolbar, let surface = menu.updatingAddress else { return stopped(menu) }
                let end = ProcessInfo.processInfo.systemUptime + 0.15
                observationEnd = end
                repeat {
                    guard gate.isRunning, !gate.recentInput, gate.inputStamp == toolbar.stamp,
                          gate.observe().pauses == toolbar.pauses, !HandsGuard.secureInputOn,
                          keyboardFocus(bound).map({ CFEqual($0, element) }) == true,
                          ProcessInfo.processInfo.systemUptime < end else { return stopped(menu) }
                    Thread.sleep(forTimeInterval: 0.025)
                    if HandsAX.isGone(surface) { break }
                    let state = menuWatch.addressSuggestions(surface, pid: bound.pid)
                    if state == .blocking { return stopped(menu) }
                    if state == .passive { break }
                } while true
                // Recheck the full menu list, focus, exact text and caret.
                continue
            }
            guard gate.isRunning else { return stopped(focusFailure(bound)) }
            if let toolbar, gate.inputStamp != toolbar.stamp || gate.observe().pauses != toolbar.pauses || gate.recentInput {
                return stopped(focusFailure(bound, "Input changed during the address edit."))
            }
            if ready {
                if observationEnd != nil, let toolbar {
                    guard let node, node.focused, Self.browserToolbar(node, bundle: bound.bundle), toolbar.matches(element),
                          keyboardFocus(bound).map({ CFEqual($0, element) }) == true, !HandsGuard.secureInputOn else {
                        return stopped(focusFailure(bound, "The address or caret could not be verified."))
                    }
                    if let menu = keyboardMenu(bound) { return stopped(menu) }
                    guard gate.isRunning, !gate.recentInput, gate.inputStamp == toolbar.stamp, gate.observe().pauses == toolbar.pauses else {
                        return stopped(focusFailure(bound, "Input changed during the address edit."))
                    }
                }
                return nil
            }
            // A missing AX reply during a toolbar update is not evidence
            // of a different owner. Never wait through an observed change,
            // a disabled field, a menu, or an interruption. No key is replayed.
            guard partial, toolbar != nil, node?.secure != true, node?.refuses != true,
                  focus.map({ CFEqual($0, element) }) ?? true, !HandsGuard.secureInputOn else {
                let issue = focus.map { CFEqual($0, element) ? "The field is unavailable." : "A different editor has focus." }
                    ?? "Keyboard ownership is unreadable."
                return stopped(focusFailure(bound, issue))
            }
            guard keyboardWindow(bound) else {
                return stopped(focusFailure(bound, "The address window could not be verified."))
            }
            guard let owner = HandsAX.focusedElement(pid: bound.pid) else {
                return stopped(focusFailure(bound, "The focused editor is unreadable."))
            }
            guard CFEqual(owner, element) else {
                return stopped(focusFailure(bound, "A different editor has focus."))
            }
            let now = ProcessInfo.processInfo.systemUptime
            let end = observationEnd ?? (now + 0.15)
            guard now < end else {
                return stopped(focusFailure(bound, "The address field did not settle."))
            }
            observationEnd = end
            Thread.sleep(forTimeInterval: 0.025)
        } while true
    }

    private func readyForInput(_ element: AXUIElement, _ bound: Bound) -> Bool {
        inputBlocker(element, bound) == nil
    }

    /// Inside a web page: an AXWebArea above it.
    static func inWebArea(_ element: AXUIElement) -> Bool { webArea(of: element) != nil }

    private static func webArea(of element: AXUIElement) -> AXUIElement? {
        var current = HandsAX.parent(element)
        for _ in 0..<40 {
            guard let here = current else { return nil }
            if HandsAX.string(here, kAXRoleAttribute) == "AXWebArea" { return here }
            current = HandsAX.parent(here)
        }
        return nil
    }

    /// A browser's own text field (its address or search bar), outside any page.
    static func browserChrome(_ node: HandsNode, bundle: String) -> Bool {
        webBrowsers.contains(bundle) && ["textbox", "searchbox", "combobox"].contains(node.role) && !inWebArea(node.element)
    }

    /// Only browser-owned fields in a native toolbar. A sheet or a toolbar
    /// inside a page must keep its own input and approval rules.
    static func browserToolbar(_ node: HandsNode, bundle: String) -> Bool {
        guard browserChrome(node, bundle: bundle) else { return false }
        var parent = HandsAX.parent(node.element)
        for _ in 0..<12 {
            guard let next = parent, let role = HandsAX.string(next, kAXRoleAttribute) else { break }
            if role == "AXToolbar" { return true }
            if ["AXWebArea", "AXSheet", "AXWindow"].contains(role) { break }
            parent = HandsAX.parent(next)
        }
        return false
    }

    /// A successful editor read is local to that editor. Finder may keep showing a
    /// provisional name indefinitely, or discard it on Escape.
    private func editorResult(_ result: Outcome, field: HandsNode, in bound: Bound) -> Outcome {
        guard result.effect == "confirmed", result.evidence == "value_changed",
              ["textbox", "searchbox", "combobox"].contains(field.role) || bound.bundle == "com.apple.finder" else { return result }
        var edit = result
        edit.verification = "editor_only"
        if bound.bundle == "com.apple.finder", field.role != "searchbox" {
            edit.effect = "unverified"
            edit.evidence = nil
        }
        return edit
    }

    /// A day/month spin field can read back the requested number without changing the
    /// page's date. Do not type into individual parts as if they were whole text fields.
    private static func componentGuard(_ node: HandsNode, web: Bool? = nil) -> Outcome? {
        guard web ?? inWebArea(node.element) else { return nil }
        var current: AXUIElement? = node.element
        for _ in 0..<8 {
            guard let here = current else { break }
            let role = HandsAX.string(here, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" || role == "AXWindow" { break }
            if ["AXDateField", "AXTimeField", "AXDateTimeArea", "AXIncrementor"].contains(role)
                || HandsAX.string(here, "AXARIARole") == "spinbutton"
                || ((HandsAX.attribute(here, "AXDateTimeComponents") as? NSNumber)?.intValue ?? 0) > 0 {
                return Outcome(status: "failed", stop: "fill_unverified",
                               detail: "Nothing was typed. This control exposes a component or stepper. Use the picker and verify the whole value before submitting.",
                               verification: "component_only")
            }
            current = HandsAX.parent(here)
        }
        return nil
    }

    /// Only a whole, named date control can authorize a composite edit. Each
    /// part must remain inside that same control through the final readback.
    private func fillDate(_ text: String, node: HandsNode, bound: Bound, settle: HandsSettle, quiet: TimeInterval) -> Outcome {
        let refused = Outcome(status: "failed", stop: "fill_unverified",
                              detail: "Check the complete date before continuing. No part will be retried.", verification: "component_only")
        guard text.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}/#) != nil else { return refused }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd"
        guard let date = format.date(from: text), format.string(from: date) == text else { return refused }
        let parts = text.split(separator: "-").map(String.init)
        let values = ["year": parts[0], "month": parts[1], "day": parts[2]]
        var fields = [String: AXUIElement]()
        var ambiguous = false
        let partial = HandsAX.walk(node.element, budget: 0.15, maxNodes: 48) { child, depth, _ in
            guard depth > 0 else { return true }
            guard !child.secure, !child.refuses else { return false }
            if child.axRole == "AXIncrementor" || HandsAX.string(child.element, "AXARIARole") == "spinbutton" {
                let names = values.keys.filter { HandsRules.words(child.name).contains($0) }
                if names.count != 1 || fields[names[0]] != nil { ambiguous = true }
                else { fields[names[0]] = child.element }
            }
            return true
        }
        guard !partial, !ambiguous, fields.count == 3, canPost else { return refused }
        let stamp = gate.inputStamp
        let pauses = gate.observe().pauses
        func valid(_ field: AXUIElement) -> Bool {
            gate.isRunning && !gate.recentInput && gate.observe().pauses == pauses && gate.inputStamp == stamp &&
                !HandsGuard.secureInputOn && keyboardWindow(bound) && owns(field, in: bound) &&
                HandsAX.isInside(field, node.element) && HandsAX.node(node.element)?.fingerprint == node.fingerprint
        }
        for name in ["year", "month", "day"] {
            guard let field = fields[name], let digits = values[name], valid(field) else { return refused }
            _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            settle.wait(quiet: quiet)
            for digit in digits {
                guard let (code, flags) = HandsSynthetic.parse(String(digit)),
                      let down = synthetic.key(code, down: true, flags: flags), let up = synthetic.key(code, down: false, flags: flags),
                      valid(field), readyForInput(field, bound) else { return refused }
                post(down, pid: bound.pid)
                post(up, pid: bound.pid)
            }
            settle.wait(quiet: quiet)
        }
        for (name, field) in fields {
            guard valid(field), let value = HandsAX.node(field)?.valueText, let actual = Int(value),
                  let wanted = values[name], actual == Int(wanted) else { return refused }
        }
        // The last digit can advance focus to another component of this date.
        // Pin only a field we just verified, never an arbitrary new responder.
        guard let focus = keyboardFocus(bound), fields.values.contains(where: { CFEqual($0, focus) }),
              valid(focus), readyForInput(focus, bound) else { return refused }
        return Outcome(effect: "confirmed", evidence: "value_changed", verification: "editor_only", focus: focus)
    }

    /// Chromium can advertise a writable slider with zero for both limits and
    /// ignore direct AX writes. Advance only after observing each previous change.
    private func adjustSlider(_ node: HandsNode, from start: Double, to target: Double,
                              bound: Bound, settle: HandsSettle, quiet: TimeInterval) -> Outcome {
        let field = node.element
        let stamp = gate.inputStamp
        let pauses = gate.observe().pauses
        let uncertain = Outcome(status: "failed", stop: "fill_unverified",
                                detail: "Check the slider. It may have moved only part of the way.")
        let increasing = target > start
        guard canPost, let (code, flags) = HandsSynthetic.parse(increasing ? "ArrowUp" : "ArrowDown"),
              keyboardWindow(bound), !HandsGuard.secureInputOn, gate.isRunning, !gate.recentInput,
              gate.inputStamp == stamp, gate.observe().pauses == pauses else {
            return focusFailure(bound)
        }
        _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard awaitFocus(field, bound: bound, settle: settle) != nil else { return focusFailure(bound) }
        func value() -> Double? {
            guard let observed = currentChoice(node, in: bound)?.valueText.flatMap(Double.init), observed.isFinite,
                  readyForInput(field, bound), !gate.recentInput, gate.inputStamp == stamp,
                  gate.observe().pauses == pauses else { return nil }
            return observed
        }
        var previous = start
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        for _ in 0..<128 {
            guard let down = synthetic.key(code, down: true, flags: flags),
                  let up = synthetic.key(code, down: false, flags: flags),
                  value() == previous, ProcessInfo.processInfo.systemUptime < deadline else { return uncertain }
            post(down, pid: bound.pid)
            post(up, pid: bound.pid)
            let until = min(deadline, ProcessInfo.processInfo.systemUptime + 0.3)
            var next: Double
            repeat {
                settle.wait(quiet: 0.01, cap: 0.02)
                guard let observed = value() else { return uncertain }
                next = observed
            } while next == previous && ProcessInfo.processInfo.systemUptime < until
            if next == target {
                settle.wait(quiet: quiet)
                guard value() == target else { return uncertain }
                return Outcome(effect: "confirmed", evidence: "value_changed", focus: field)
            }
            guard (increasing ? next > previous && next < target : next < previous && next > target),
                  abs(target - next) >= abs(next - previous) else { return uncertain }
            previous = next
        }
        return uncertain
    }

    private func editableWindow(_ bound: Bound) -> Bool {
        bound.panel == nil ? HandsWindows.sheetElements(of: bound.window).isEmpty : keyboardWindow(bound)
    }

    /// Choose a single write path and read it back without replaying uncertain
    /// input. This verifies the editor, never a committed file.
    private func fill(_ text: String, into node: HandsNode, bound: Bound, settle: HandsSettle, quiet: TimeInterval,
                      formatted: String?, checkApproval: () -> Outcome?) -> Outcome {
        let element = node.element
        let web = Self.inWebArea(element)
        if node.role == "date", web { return fillDate(text, node: node, bound: bound, settle: settle, quiet: quiet) }
        if node.role == "slider" {
            func limit(_ attribute: String) -> Double? {
                let raw = HandsAX.attribute(element, attribute)
                if let string = raw as? String { return Double(string) }
                return HandsValidator.number(raw)
            }
            guard let value = Double(text), value.isFinite,
                  let low = limit(kAXMinValueAttribute), let high = limit(kAXMaxValueAttribute),
                  settable(element, kAXValueAttribute),
                  let current = currentChoice(node, in: bound), let before = current.valueText.flatMap(Double.init),
                  before.isFinite, low.isFinite, high.isFinite else {
                return Outcome(status: "failed", stop: "not_supported", detail: "Check the slider's range and current value.")
            }
            if before == value { return Outcome(effect: "confirmed") }
            if web, low == 0, high == 0 {
                // With no usable bounds, restrict key-based edits to whole
                // percentages. Never probe arbitrary distances or fractions.
                guard (0...100).contains(before), (0...100).contains(value),
                      before.rounded() == before, value.rounded() == value else {
                    return Outcome(status: "failed", stop: "not_supported",
                                   detail: "The slider did not expose a range. Check its limits and step before editing.")
                }
                return adjustSlider(current, from: before, to: value, bound: bound, settle: settle, quiet: quiet)
            }
            guard low < high, low <= value, value <= high else {
                return Outcome(status: "failed", stop: "not_supported", detail: "Check the slider's range and current value.")
            }
            guard gate.isRunning, !gate.recentInput, editableWindow(bound), owns(element, in: bound) else { return focusFailure(bound) }
            let requested: CFTypeRef
            if current.value is String { requested = text as CFString }
            else { requested = NSNumber(value: value) }
            if let failure = checkApproval() { return failure }
            guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
            _ = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, requested)
            settle.wait(quiet: quiet)
            guard currentChoice(node, in: bound)?.valueText.flatMap(Double.init) == value else {
                return Outcome(status: "failed", stop: "fill_unverified", detail: "The slider did not confirm the requested value.")
            }
            return Outcome(effect: "confirmed", evidence: "value_changed")
        }
        if let blocked = Self.componentGuard(node, web: web) { return blocked }
        let chrome = !web && Self.browserChrome(node, bundle: bound.bundle)
        let valueSettable = settable(element, kAXValueAttribute)
        guard ["textbox", "searchbox", "combobox"].contains(node.role) || valueSettable else {
            return Outcome(status: "failed", stop: "not_editable")
        }
        var unverified = Outcome(status: "failed", stop: "fill_unverified", detail: "Check \(Self.describe(node)) for a partial edit. The complete text could not be verified.")
        unverified.focus = element
        // An AX write addressed directly to a native field needs no keyboard activation.
        // A slow or failed response does not mean the app ignored the edit. Never replay it.
        if bound.bundle == "com.apple.finder", node.role == "textbox" {
            guard keyboardFocus(bound).map({ CFEqual($0, element) }) == true, Self.selectedRange(element) != nil else {
                return focusFailure(bound, "Enter rename mode on the selected item before editing its name.")
            }
        }
        if !web, !chrome, valueSettable {
            if !liveInput || NSWorkspace.shared.frontmostApplication?.processIdentifier == bound.pid && keyboardWindow(bound) {
                gate.backgroundWork(in: nil)
                if gate.recentInput, gate.pauseByYou(.key) { return Outcome(status: "not_run", interrupted: true) }
                guard gate.isRunning, owns(element, in: bound) else { return focusFailure(bound) }
                AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                settle.wait(quiet: quiet)
            }
            guard owns(element, in: bound), editableWindow(bound),
                  HandsAX.node(element)?.secure == false, gate.isRunning else { return focusFailure(bound) }
            let before = Self.readBack(element)
            guard gate.isRunning, owns(element, in: bound), HandsAX.node(element)?.secure == false,
                  editableWindow(bound) else { return focusFailure(bound) }
            if let failure = checkApproval() { return failure }
            guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
            _ = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString)
            settle.wait(quiet: quiet)
            if bound.panel != nil {
                guard settledEdit(element, editor: element, bound: bound, settle: settle,
                                  expected: text, before: before, formatted: formatted) != nil else { return unverified }
            } else {
                guard owns(element, in: bound),
                      verifiedEdit(Self.readBack(element), expected: text, before: before, formatted: formatted) else { return unverified }
            }
            var done = Outcome(effect: "confirmed", evidence: "value_changed")
            done.focus = element
            return done
        }
        gate.backgroundWork(in: nil)
        if gate.recentInput, gate.pauseByYou(.key) { return Outcome(status: "not_run", interrupted: true) }
        guard keyboardWindow(bound), gate.isRunning, owns(element, in: bound) else { return focusFailure(bound) }
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        settle.wait(quiet: quiet)
        guard let editor = awaitFocus(element, bound: bound, settle: settle) else {
            return keyboardMenu(bound) ?? focusFailure(bound)
        }
        if let blocked = inputBlocker(editor, bound) { return blocked }
        let readable = Self.readBack(element)
        let current = readable ?? ""
        if web, readable == nil {
            return Outcome(status: "failed", stop: "fill_unverified", detail: "The field value is unreadable. No text was sent.")
        }
        if readable == text { return Outcome(effect: "noop", focus: editor) }
        var selected = web && readable == ""
        // Selecting by range needs the text length. An unreadable field needs keyboard selection.
        if !selected, readable != nil, settable(element, kAXSelectedTextRangeAttribute) {
            var range = CFRange(location: 0, length: current.utf16.count)
            if let value = AXValueCreate(.cfRange, &range) {
                guard readyForInput(editor, bound), owns(element, in: bound) else { return focusFailure(bound) }
                let result = AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value)
                selected = selectionSettled("0:\(current.utf16.count)", in: element, editor: editor, bound: bound, settle: settle)
                if !selected && axDone(result) {
                    return Outcome(status: "failed", stop: "fill_unverified", detail: "The selection could not be verified. No text was sent.")
                }
            }
        }
        if !web, !chrome, selected, settable(element, kAXSelectedTextAttribute) {
            guard readyForInput(editor, bound), owns(element, in: bound) else { return focusFailure(bound) }
            _ = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
            settle.wait(quiet: quiet)
            guard owns(element, in: bound), HandsText.exact(Self.readBack(element), text) else { return unverified }
            var done = Outcome(effect: "confirmed", evidence: "value_changed")
            done.focus = editor
            return done
        }
        guard canPost else { return unverified }
        if HandsGuard.secureInputOn { return Outcome(status: "not_run", stop: "secure_input") }
        func lostFocus(partial: Bool = false) -> Outcome? {
            guard owns(element, in: bound) else {
                return focusFailure(bound, "Foveo stopped filling the field. Check for a partial edit.")
            }
            return inputBlocker(editor, bound, partial: partial)
        }
        if let lost = lostFocus() { return lost }
        if !selected, let (code, flags) = HandsSynthetic.parse("Meta+a") {
            guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
            if let down = synthetic.key(code, down: true, flags: flags) { post(down, pid: bound.pid) }
            // A press already sent gets its release, whatever happens in between.
            if let up = synthetic.key(code, down: false, flags: flags) { post(up, pid: bound.pid) }
            Thread.sleep(forTimeInterval: 0.03)
        }
        if let lost = lostFocus() { return lost }
        if let readable, !readable.isEmpty,
           !selectionSettled("0:\(readable.utf16.count)", in: element, editor: editor, bound: bound, settle: settle) {
            if let blocked = keyboardMenu(bound) { return blocked }
            return Outcome(status: "failed", stop: "fill_unverified", detail: "The complete selection could not be verified. No text was sent.")
        }
        if let failure = checkApproval() { return failure }
        if web, Self.readBack(element) != readable { return unverified }
        if text.isEmpty {
            if let blocked = inputBlocker(editor, bound) { return blocked }
            guard gate.isRunning else { return Outcome(status: "unknown", interrupted: true) }
            if let (code, flags) = HandsSynthetic.parse("Backspace") {
                if let down = synthetic.key(code, down: true, flags: flags) { post(down, pid: bound.pid) }
                if let up = synthetic.key(code, down: false, flags: flags) { post(up, pid: bound.pid) }
            }
        } else {
            if let stopped = postText(text, editor: editor, bound: bound) { return stopped }
        }
        settle.wait(quiet: quiet)
        if let lost = lostFocus(partial: true) { return lost }
        // Read back what the field now holds, every character of it.
        let after = web ? settledEdit(element, editor: editor, bound: bound, settle: settle,
                                         expected: text, before: readable, formatted: formatted) : Self.readBack(element)
        guard verifiedEdit(after, expected: text, before: readable, formatted: formatted) else { return unverified }
        var done = Outcome(effect: "confirmed", evidence: "value_changed")
        done.focus = element
        return done
    }

    /// A control as the pill and the agent read it: its role and name.
    static func describe(_ node: HandsNode) -> String {
        let role = node.role.isEmpty ? "the control" : "the \(node.role)"
        return node.name.isEmpty ? role : "\(role) \"\(HandsAX.clean(node.name, 40))\""
    }

    private static func protectedWindow(_ pid: pid_t) -> Bool {
        let bundle = HandsWindows.bundleID(pid)
        return HandsGuard.systemSecurity.contains(bundle) || HandsGuard.passwordManagers.contains(bundle)
    }

    /// A renderer can move or cover an item between a reveal and a press.
    /// Only accept its own hit or non-interactive content inside that control.
    private func pageHit(_ node: HandsNode, bound: Bound, system: Bool) -> Bool {
        guard let rect = node.frame, owns(node.element, in: bound), HandsWindows.sheetElements(of: bound.window).isEmpty,
              let fresh = HandsAX.node(node.element), fresh.frame == rect, fresh.fingerprint == node.fingerprint,
              !fresh.refuses, !fresh.secure, menusNow(bound).isEmpty,
              let hit = HandsAX.hit(at: CGPoint(x: rect.midX, y: rect.midY), in: system ? nil : bound.pid) else { return false }
        var current = hit
        for _ in 0..<16 {
            if CFEqual(current, node.element) { return true }
            guard let child = HandsAX.node(current), !child.secure, !HandsAX.interactive.contains(child.role),
                  let parent = HandsAX.parent(current) else { return false }
            current = parent
        }
        return false
    }

    /// A control that ignores AXPress: a real click, announced, from the pointer the person can see.
    /// Move, check the gate, down, up (the release always follows a press already sent).
    private func click(_ node: HandsNode, bound: Bound, settle: HandsSettle, quiet: TimeInterval, webPauses: Int64?,
                       checkApproval: () -> Outcome? = { nil }, approvedButton: ApprovedButton? = nil) -> Outcome {
        guard let frame = node.frame, canPost else { return Outcome(status: "failed", stop: "needs_accessibility") }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        func stillThere(_ node: HandsNode) -> Bool {
            if let webPauses {
                guard keyboardWindow(bound), pageHit(node, bound: bound, system: true),
                      gate.observe().pauses == webPauses else { return false }
                if ["checkbox", "switch"].contains(node.role) {
                    guard let current = currentChoice(node, in: bound), current.checked == node.checked else { return false }
                }
            }
            guard HandsAX.node(node.element)?.frame == frame, !gate.pillContains(point) else { return false }
            let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
            return HandsWindows.cover(at: point, in: rows, me: getpid(), window: bound.id, pid: bound.pid,
                                      companions: companions(bound), security: Self.protectedWindow) == .clear
        }
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != bound.pid {
            activateWindow(pid: bound.pid, window: bound.id, element: bound.window, allowed: { [gate] in gate.isRunning })
            report(.acting(HandsActing(intent: "Using the pointer", step: "Clicking \"\(HandsAX.clean(node.name, 40))\" in \(bound.app)",
                                       target: Self.cocoa(frame), note: "Foveo is using the pointer"), agent: nil))
            Thread.sleep(forTimeInterval: 0.25)
        }
        // The bar moves out of the way first; a click that would still land on it is not made.
        clearPath(HandsPillPlacement.keepOut(target: frame, path: [point], window: windowFrame(bound)))
        if gate.pillContains(point) { return Outcome(status: "failed", stop: "occluded", detail: "Foveo's pill covers that control.") }
        guard gate.isRunning, let move = synthetic.move(to: point) else { return Outcome(status: "not_run", interrupted: true) }
        let before = HandsObserved.read(pid: bound.pid, window: bound.window)
        func verifyPosition() -> Outcome? {
            let candidate = approvedButton?.current ?? node
            if stillThere(candidate) { return nil }
            guard let approvedButton, HandsAX.isGone(candidate.element) else {
                return Outcome(status: "failed", stop: "target_changed")
            }
            if let failure = checkApproval() { return failure }
            guard stillThere(approvedButton.current) else { return Outcome(status: "failed", stop: "target_changed") }
            return nil
        }
        if approvedButton != nil, let failure = checkApproval() { return failure }
        if let failure = verifyPosition() { return failure }
        post(move)
        gate.anchor(point)
        // Let hover handlers publish their replacement before the final
        // approval and hit checks. No down event has been sent yet.
        if approvedButton != nil { settle.wait(quiet: 0.08, cap: 0.2) }
        else { Thread.sleep(forTimeInterval: 0.03) }
        let stamp = gate.inputStamp
        if let failure = checkApproval() { return failure }
        if let failure = verifyPosition() { return failure }
        if let webPauses, gate.observe().pauses != webPauses { return Outcome(status: "failed", stop: "target_changed") }
        guard gate.inputStamp == stamp else { return Outcome(status: "failed", stop: "input_during_approval") }
        guard gate.isRunning, let down = synthetic.mouse(.leftMouseDown, at: point),
              let up = synthetic.mouse(.leftMouseUp, at: point) else { return Outcome(status: "not_run", interrupted: true) }
        menuWatch.notePress(point, pid: bound.pid)
        post(down)
        // A redraw between down and up cancels a browser click. Queue the
        // pair together for approved buttons. Never replay either event.
        if approvedButton == nil { Thread.sleep(forTimeInterval: 0.03) }
        post(up)
        settle.wait(quiet: quiet)
        if webPauses != nil, ["checkbox", "switch"].contains(node.role) {
            return Outcome(effect: "sent", interrupted: !gate.isRunning, verification: "dispatch_only")
        }
        let gone = webPauses == nil && HandsAX.isGone(node.element)
        let after = HandsObserved.read(pid: bound.pid, window: bound.window)
        let evidence = gone ? "element_gone" : HandsObserved.evidence(
            before: before, after: after, includeFocus: webPauses == nil || node.role != "button")
        return Outcome.read(evidence, interrupted: !gate.isRunning)
    }

    private static func imagePoints(_ step: JSONObject) -> [(Double, Double)] {
        switch step.string("do") {
        case "click_at": return [step].compactMap(HandsPointer.coordinates)
        case "drag": return [step["from"], step["to"]].compactMap(HandsPointer.coordinates)
        default: return (step["points"] as? [Any] ?? []).compactMap(HandsPointer.coordinates)
        }
    }

    /// What a pointer step would press on, at each point where a button goes down or up.
    struct PointerRead {
        /// A name for a consequential action, "" if unreadable, nil otherwise.
        var submit: String?
        var hits: [HitReport] = []
        /// The window's frame when read, so a re-check after an approval sees a window that moved.
        var frame: CGRect?

        /// Who and what is under each point, and where the window is: equal before and after an approval, or
        /// the step stops with target_changed.
        var signature: [String] { hits.map(\.signature) + [frame.map { "\($0.minX),\($0.minY),\($0.width),\($0.height)" } ?? "-"] }
    }

    /// The picture map a step's points use: the one the running step captured when it was classified (passed in,
    /// even when that was none, so a look that lands mid-step never moves the point); with none passed (a
    /// preview), this window's latest look's.
    private func imageMap(_ bound: Bound, captured: HandsShot.ImageMap??) -> HandsShot.ImageMap? {
        Self.imageMap(captured: captured, latest: stateLock.withLock { observations[bound.id]?.matching(bound)?.picture?.map })
    }

    static func imageMap(captured: HandsShot.ImageMap??, latest: @autoclosure () -> HandsShot.ImageMap?) -> HandsShot.ImageMap? {
        if let captured { return captured }
        return latest()
    }

    /// A point in the step's space as global display points, or nil outside the window (or, in space image,
    /// outside its latest picture, or with none).
    private func mapPoint(_ x: Double, _ y: Double, space: String, bound: Bound, frame: CGRect, captured: HandsShot.ImageMap??) -> CGPoint? {
        guard space == "image" else { return HandsPointer.map(x, y, space: space, in: frame) }
        guard let map = imageMap(bound, captured: captured), let local = map.point(x, y) else { return nil }
        return HandsPointer.map(Double(local.x), Double(local.y), space: "window", in: frame)
    }

    /// The point is on a display.
    static func onDisplay(_ point: CGPoint) -> Bool {
        var count: UInt32 = 0
        return CGGetDisplaysWithPoint(point, 0, nil, &count) == .success && count > 0
    }

    private func pointerRead(_ step: JSONObject, bound: Bound, bringForward: Bool, captured: HandsShot.ImageMap?? = nil) -> PointerRead {
        let verb = step.string("do")
        let space = step["space"] as? String ?? "normalized"
        var frame = windowFrame(bound)
        if frame == nil, bringForward, activateWindow(pid: bound.pid, window: bound.id, element: bound.window, allowed: { [gate] in gate.isRunning }) {
            frame = windowFrame(bound)
        }
        var ends: [Any?]
        switch verb {
        case "click_at": ends = [[step["x"] ?? -1, step["y"] ?? -1]]
        case "drag": ends = [step["from"], step["to"]]
        default:
            let points = step["points"] as? [Any] ?? []
            ends = [points.first, points.last]
        }
        let press: JSONObject = ["do": "press"]
        var read = PointerRead(frame: frame)
        for end in ends {
            if let (x, y) = HandsPointer.coordinates(end) {
                // A window that is not on screen cannot be read: ask, rather than press something unseen.
                guard let frame else {
                    read.submit = read.submit ?? ""
                    read.hits.append(HitReport(submitName: ""))
                    continue
                }
                guard let point = mapPoint(x, y, space: space, bound: bound, frame: frame, captured: captured) else { continue }
                // Classify what the gesture will hit, not the bar before it has dodged.
                if bringForward, gate.pillContains(point) {
                    clearPath(HandsPillPlacement.keepOut(target: CGRect(origin: point, size: .zero), path: [point], window: frame))
                }
                let hit = Self.onOwner(bound.pid) { hitAt(point, pid: bound.pid) }
                read.hits.append(hit)
                if read.submit == nil { read.submit = hit.submitName }
            } else if let target = end as? JSONObject, case .node(let node, let ref) = resolve(target, in: bound) {
                // The pointer goes to the control's centre: what is there is what it reaches, a menu or palette
                // over it included.
                guard let box = node.frame else {
                    read.submit = read.submit ?? ""
                    read.hits.append(HitReport(submitName: ""))
                    continue
                }
                var hit = Self.onOwner(bound.pid) { hitAt(CGPoint(x: box.midX, y: box.midY), pid: bound.pid) }
                if hit.submitName == nil, tier(press, node) == "submit" { hit.submitName = node.name }
                if hit.ref == nil, let reached = hit.node, CFEqual(reached.element, node.element) { hit.ref = ref }
                read.hits.append(hit)
                if read.submit == nil { read.submit = hit.submitName }
            }
        }
        return read
    }

    /// What a press at a point lands on: the control (lifted from the text inside it), its ref, whether it sends,
    /// pays or deletes, and the menu it sits in.
    struct HitReport {
        var node: HandsNode?
        var ref: String?
        /// nil: nothing there sends, pays or deletes. A name: that control does. "": it cannot be read.
        var submitName: String?
        var readable = false
        var inMenu = false
        /// The AXMenu the point lies in, if any.
        var menu: AXUIElement?
        var pid: pid_t?
        var windowID: CGWindowID?

        /// The control itself, not only its role and name: another button called the same taking the point after
        /// an Allow is a different target.
        var signature: String { "\(pid ?? 0)|\(windowID ?? 0)|\(node?.axRole ?? "")|\(node?.name ?? "")|\(node.map { CFHash($0.element) } ?? 0)" }

        /// As a step result reports it.
        var json: JSONObject? {
            guard let node else { return nil }
            var out = JSONObject()
            if !node.role.isEmpty { out["role"] = String(node.role.prefix(64)) }
            if !node.name.isEmpty { out["name"] = HandsAX.cap(node.name) }
            if let ref { out["ref"] = ref }
            return out.isEmpty ? nil : out
        }
    }

    /// What a press at this point (global, top-left origin) would land on, asked of the whole system: an open
    /// context menu sits in a pop-up layer above every window, so asking only the window would miss it.
    /// `submitName` nil: nothing there sends, pays or deletes. A name: that control does. "": it cannot be read
    /// (nothing readable, another app's element, or a menu item with no name), so the step asks first. On the
    /// owner thread.
    private func hitAt(_ point: CGPoint, pid: pid_t) -> HitReport {
        let press: JSONObject = ["do": "press"]
        // Always the whole system (menus included). Only Foveo's own sample window, asked from its own main
        // thread, may need its app to answer instead; for any other app no answer means ask.
        guard var element = HandsAX.hit(at: point) ?? (pid == getpid() ? HandsAX.hit(at: point, in: pid) : nil),
              let first = HandsAX.node(element) else { return HitReport(submitName: "") }
        var report = HitReport(readable: true, pid: HandsAX.pid(element), windowID: HandsAX.windowID(element))
        // Something of another app there (a pop-up, a menu, a panel): it is not this window's to classify.
        guard report.pid == pid else {
            report.submitName = ""
            report.node = first
            return report
        }
        var submit: String??
        var readableItem = false
        var unreadable = false
        // The text inside a button or menu item answers first: its control is a parent or two up.
        for _ in 0..<8 {
            // An ancestor that cannot be read might be the button: ask.
            guard let node = HandsAX.node(element) else { unreadable = true; break }
            if report.node == nil, HandsAX.interactive.contains(node.role) { report.node = node }
            if submit == nil, tier(press, node) == "submit" { submit = .some(node.name.isEmpty ? HandsAX.clean(node.said) : node.name) }
            switch node.axRole {
            case "AXMenuItem":
                report.inMenu = true
                // A menu item that says nothing could be anything, Delete included.
                if HandsAX.clean(node.name + " " + node.said).isEmpty { if submit == nil { submit = .some("") } } else { readableItem = true }
            case "AXMenu":
                report.inMenu = true
                report.menu = element
            default: break
            }
            if ["AXWindow", "AXApplication", "AXMenu", "AXMenuBar"].contains(node.axRole) { break }
            guard let up = HandsAX.parent(element) else { break }
            element = up
        }
        report.node = report.node ?? first
        report.windowID = report.node.flatMap { HandsAX.windowID($0.element) } ?? report.windowID
        if let node = report.node { report.ref = refsLock.withLock { refs.register(node) } }
        if let submit { report.submitName = submit }
        else if unreadable { report.submitName = "" }
        // In a menu but on no item Foveo can read (a gap, a custom view): ask.
        else if report.inMenu, !readableItem { report.submitName = "" }
        return report
    }

    /// click_at, drag and stroke: real pointer input inside the bound window, brought to the front first.
    /// Every point must fall inside the window and show there (not under another window or Foveo's pill).
    /// The gate is checked before every event, and a pressed button is always released.
    private func gesture(_ step: JSONObject, bound: Bound, settle: HandsSettle, quiet: TimeInterval,
                         checkApproval: () -> Outcome? = { nil }) -> Outcome {
        guard canPost else { return Outcome(status: "failed", stop: liveInput ? "needs_accessibility" : "live_input_off") }
        if HandsGuard.secureInputOn { return Outcome(status: "not_run", stop: "secure_input") }
        let verb = step.string("do")
        let space = step["space"] as? String ?? "normalized"
        // Real pointer input lands on whatever is in front: bring the window there first.
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != bound.pid || windowFrame(bound) == nil {
            activateWindow(pid: bound.pid, window: bound.id, element: bound.window, allowed: { [gate] in gate.isRunning })
            guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
        }
        guard let frame = windowFrame(bound) else { return Outcome(status: "failed", stop: "window_hidden") }
        guard frame == pointerFrame else {
            return Outcome(status: "failed", stop: frame.size == pointerFrame?.size ? "target_changed" : "window_resized")
        }
        // The map this step was classified with (gestures run only inside a run's pointer step).
        let captured = stateLock.withLock { stepImageMap }
        if space == "image", imageMap(bound, captured: captured) == nil {
            return Outcome(status: "failed", stop: "not_supported",
                           detail: "Get a fresh look or proof picture of this window before pointing at pixels.")
        }

        func mapped(_ value: Any?) -> CGPoint? {
            if let (x, y) = HandsPointer.coordinates(value) { return mapPoint(x, y, space: space, bound: bound, frame: frame, captured: captured) }
            guard let target = value as? JSONObject, case .node(let node, _) = resolve(target, in: bound), let box = node.frame,
                  frame.contains(CGPoint(x: box.midX, y: box.midY)) else { return nil }
            return CGPoint(x: box.midX, y: box.midY)
        }
        var anchors = [CGPoint]()
        switch verb {
        case "click_at":
            guard let point = mapPoint(HandsValidator.number(step["x"]) ?? -1, HandsValidator.number(step["y"]) ?? -1, space: space, bound: bound,
                                       frame: frame, captured: captured) else {
                return Outcome(status: "failed", stop: "out_of_bounds")
            }
            anchors = [point]
        case "drag":
            guard let from = mapped(step["from"]), let to = mapped(step["to"]) else {
                let target = [step["from"], step["to"]].contains { $0 is JSONObject && HandsPointer.coordinates($0) == nil }
                return Outcome(status: "failed", stop: target ? "not_found" : "out_of_bounds")
            }
            anchors = [from, to]
        default:
            let raw: [Any] = step["points"] as? [Any] ?? []
            let points: [CGPoint?] = raw.map { mapped($0) }
            guard points.count >= 2, points.allSatisfy({ $0 != nil }) else { return Outcome(status: "failed", stop: "out_of_bounds") }
            anchors = points.compactMap { $0 }
        }
        // A point on no display (the window runs off the screen there) reaches nothing the person can see.
        if anchors.contains(where: { !Self.onDisplay($0) }) { return Outcome(status: "failed", stop: "off_display") }
        let duration = step["duration_ms"] as? Int ?? (verb == "drag" ? 400 : 600)
        let path = verb == "click_at" ? anchors : HandsPointer.path(through: anchors, count: HandsPointer.samples(duration: duration, points: anchors.count))
        // Everything the pointer will touch must show in this window, or in one of the app's own palettes
        // over it (Freeform's pen tools). Another app's window, or another document or dialog of the same
        // app, covers it: say which, and where.
        let own = self.companions(bound)
        let cover: (CGPoint, [[String: Any]]) -> HandsWindows.Cover = { point, rows in
            HandsWindows.cover(at: point, in: rows, me: getpid(), window: bound.id, pid: bound.pid, companions: own, security: Self.protectedWindow)
        }
        let onScreen = { HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)) }
        // The bar moves out of the pointer's way, and the gate knows where it went, before anything is checked.
        clearPath(HandsPillPlacement.keepOut(target: CGRect(origin: anchors[0], size: .zero), path: path, window: frame))
        let rows = onScreen()
        for point in path {
            if gate.pillContains(point) { return Outcome(status: "failed", stop: "occluded", detail: "Foveo's pill covers part of that path.") }
            switch cover(point, rows) {
            case .clear: continue
            case .security: return Outcome(status: "not_run", stop: "system_security")
            case .covered(let blocker): return Outcome(status: "failed", stop: "occluded", detail: blocker.describe(over: frame))
            case .missing: return Outcome(status: "failed", stop: "window_hidden")
            }
        }
        // And again before every event: a window that opens mid-stroke stops it, and the button is released.
        guard pointerRead(step, bound: bound, bringForward: false, captured: captured).signature == pointerSignature else {
            return Outcome(status: "failed", stop: windowFrame(bound)?.size == frame.size ? "target_changed" : "window_resized")
        }
        var geometryFailure: String?
        let clear: (CGPoint) -> Bool = { [self, gate] point in
            let rows = onScreen()
            guard let row = rows.first(where: { $0[kCGWindowNumber as String] as? Int == Int(bound.id) }),
                  let rect = row[kCGWindowBounds as String] as? NSDictionary, let now = CGRect(dictionaryRepresentation: rect),
                  now == frame else {
                geometryFailure = windowFrame(bound)?.size == frame.size ? "target_changed" : "window_resized"
                return false
            }
            return !gate.pillContains(point) && cover(point, rows) == .clear
        }
        // What the press lands on, its value, and every element already in the window, so only a change tied to
        // the hit or the path can confirm the gesture.
        let box = path.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }.insetBy(dx: -2, dy: -2)
        let (hit, hitBefore, elementsBefore, before) = Self.onOwner(bound.pid) {
            let hit = hitAt(anchors[0], pid: bound.pid)
            return (hit, HandsObserved.HitState.read(hit.node?.element), HandsObserved.elements(in: bound.window, box: box),
                    HandsObserved.read(pid: bound.pid, window: bound.window))
        }

        let post: (CGEvent) -> Void = { [weak self, gate] event in
            if [.leftMouseDown, .rightMouseDown].contains(event.type) { self?.menuWatch.notePress(event.location, pid: bound.pid) }
            self?.post(event)
            gate.anchor(event.location)
        }
        var refused: Outcome?
        func event(_ type: CGEventType, _ point: CGPoint, _ count: Int = 0) -> CGEvent? {
            if type == .leftMouseDown || type == .rightMouseDown {
                let stamp = gate.inputStamp
                if let failure = checkApproval() { refused = failure; return nil }
                // The form read can span a layout update. Check the hit and
                // cover again at each down, including the second click.
                guard pointerRead(step, bound: bound, bringForward: false, captured: captured).signature == pointerSignature,
                      Self.onOwner(bound.pid, { hitAt(point, pid: bound.pid).signature }) == hit.signature,
                      clear(point) else {
                    refused = Outcome(status: "failed", stop: geometryFailure ?? "target_changed")
                    return nil
                }
                guard gate.inputStamp == stamp else {
                    refused = Outcome(status: "failed", stop: "input_during_approval")
                    return nil
                }
                guard gate.isRunning else { return nil }
            }
            return synthetic.mouse(type, at: point, clickState: count)
        }
        let result: HandsPointer.Result
        if verb == "click_at" {
            result = HandsPointer.click(at: anchors[0], clicks: step["clicks"] as? Int ?? 1, right: step["button"] as? String == "right",
                                        interval: 0.03, running: { gate.isRunning }, clear: clear,
                                        event: event, post: post, pause: { Thread.sleep(forTimeInterval: $0) })
        } else {
            let interval = min(0.016, max(0.008, Double(duration) / 1000 / Double(max(1, path.count))))
            result = HandsPointer.press(along: path, interval: interval, running: { gate.isRunning }, clear: clear,
                                        event: { event($0, $1) }, post: post, pause: { Thread.sleep(forTimeInterval: $0) })
        }
        if var refused {
            if case .interrupted = result {
                refused.effect = "sent"
                refused.verification = "dispatch_only"
                refused.detail = "One click was sent. The second was withheld. Check the result before continuing."
            }
            refused.hit = hit.json
            return refused
        }
        var out: Outcome
        switch result {
        case .notStarted: out = Outcome(status: "not_run", interrupted: true)
        case .interrupted: out = Outcome(status: "unknown", interrupted: true)
        case .blocked:
            if let geometryFailure { return Outcome(status: "failed", stop: geometryFailure, detail: Self.reasonText[geometryFailure]) }
            out = Outcome(status: "failed", stop: "occluded", detail: "Something came over the window during the gesture. Foveo stopped and let go of the button.")
        case .completed:
            settle.wait(quiet: quiet)
            // A stroke on a canvas changes nothing Accessibility reads: it was sent, and a look with an image
            // shows what it drew. A menu closing or focus moving is never proof.
            let (hitAfter, elementsAfter, after) = Self.onOwner(bound.pid) {
                (HandsObserved.HitState.read(hit.node?.element), HandsObserved.elements(in: bound.window, box: box),
                 HandsObserved.read(pid: bound.pid, window: bound.window))
            }
            let evidence = HandsObserved.pointerEvidence(before: before, after: after, hitBefore: hitBefore, hitAfter: hitAfter,
                                                         createdInPath: HandsObserved.createdInPath(before: elementsBefore, after: elementsAfter))
            out = Outcome.read(evidence, interrupted: !gate.isRunning)
        }
        out.hit = hit.json
        return out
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
            guard active(), axDone(AXUIElementPerformAction(node.element, kAXPressAction as CFString)) else { return changed }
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
        let pressed = AXUIElementPerformAction(item.element, action as CFString)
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

    private func select(_ option: String, in node: HandsNode, bound: Bound, settle: HandsSettle, quiet: TimeInterval,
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
        if node.axRole == "AXComboBox", settable(node.element, kAXValueAttribute) {
            if let failure = checkApproval() { return failure }
            guard owns(node.element, in: bound), gate.isRunning else { return focusFailure(bound) }
            AXUIElementSetAttributeValue(node.element, kAXValueAttribute as CFString, option as CFString)
            settle.wait(quiet: quiet)
            return HandsAX.node(node.element)?.valueText == option ? Outcome(effect: "confirmed", evidence: "value_changed") : Outcome(effect: "noop", stop: "noop")
        }
        if node.axRole == "AXPopUpButton" {
            // AXShowMenu (or AXPress) opens the menu without moving the pointer. A timer in every run-loop
            // mode then finds and presses the item: it fires inside the menu's own tracking loop too, which is
            // where an open menu in Foveo's own process keeps this thread.
            let opener = !Self.webBrowsers.contains(bound.bundle) && actions(node.element).contains(kAXShowMenuAction as String)
                ? kAXShowMenuAction : kAXPressAction
            var pressed = false
            let finder = Timer(timeInterval: 0.03, repeats: true) { timer in
                var item: AXUIElement?
                HandsAX.walk(node.element, budget: 0.2) { child, _, _ in
                    if child.axRole == "AXMenuItem", matches(child.name) { item = child.element }
                    return item == nil
                }
                guard let item else { return }
                _ = AXUIElementPerformAction(item, kAXPressAction as CFString)
                pressed = true
                timer.invalidate()
            }
            RunLoop.current.add(finder, forMode: .common)
            _ = AXUIElementPerformAction(node.element, opener as CFString)
            let end = Date().addingTimeInterval(1.5)
            while !pressed, Date() < end { CFRunLoopRunInMode(.defaultMode, 0.03, true) }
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
            settle.wait(quiet: quiet)
            return (HandsAX.node(node.element)?.valueText ?? "").lowercased() == want ? Outcome(effect: "confirmed", evidence: "value_changed") : Outcome(effect: "noop", stop: "noop")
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
            _ = AXUIElementPerformAction(target.element, kAXPressAction as CFString)
        }
        settle.wait(quiet: quiet)
        let after = HandsAX.node(target.element)
        let chosen = after?.checked == true || (HandsAX.attribute(target.element, kAXSelectedAttribute) as? Bool) == true
        if chosen { return Outcome(effect: "confirmed", evidence: after?.checked != nil ? "checked_changed" : "value_changed") }
        // The app said something changed, but nothing Foveo reads shows the choice.
        return settle.changed ? Outcome(effect: "unverified") : Outcome(effect: "noop", stop: "noop")
    }

    private static func pagesDocument(_ step: JSONObject) -> Bool {
        step.string("do") == "scroll" && step["target"] == nil && ["", "page_down", "page_up"].contains(step.string("by"))
    }

    /// The first AXScrollArea in a browser may belong to its sidebar. Send
    /// one wheel event inside the page and observe the same content moving.
    private func scrollPage(down: Bool, bound: Bound, settle: HandsSettle, quiet: TimeInterval) -> Outcome {
        gate.backgroundWork(in: nil)
        if gate.recentInput, gate.pauseByYou(.pointer) { return Outcome(status: "not_run", interrupted: true) }
        let pauses = gate.observe().pauses
        let changed = Outcome(status: "failed", stop: "target_changed", detail: "The page or its viewport changed. Look again.")
        guard canPost, keyboardWindow(bound), let page = Self.webArea(bound.window), owns(page, in: bound),
              let frame = HandsAX.node(page)?.frame, let window = windowFrame(bound) else {
            return focusFailure(bound, "The browser page must be visible in the active window to scroll it.")
        }
        let viewport = window.intersection(frame)
        guard viewport.height > 8, viewport.width > 8 else { return changed }
        // A wheel over a nested list can move its rows while the document stays
        // still. Avoid those bounds, and track the container itself, never its rows.
        func nested(_ item: HandsNode) -> Bool {
            ["AXScrollArea", "AXScrollBar", "AXWebArea", "AXList", "AXTable", "AXOutline", "AXGrid"].contains(item.axRole)
        }
        var excluded = [CGRect]()
        var content = [HandsNode]()
        HandsAX.walk(page, budget: 0.15, maxNodes: 300) { item, depth, _ in
            guard depth > 0 else { return true }
            let container = nested(item)
            if let rect = item.frame, rect.height > 1, rect.width > 1, viewport.intersects(rect) {
                if container { excluded.append(rect.insetBy(dx: -2, dy: -2)) }
                if content.count < 12, !item.secure,
                   container || ["text", "heading", "button", "link", "img", "textbox"].contains(item.role) {
                    content.append(item)
                }
            }
            return !container
        }
        let points = [(0.5, 0.5), (0.5, 0.125), (0.5, 0.875), (0.125, 0.5), (0.875, 0.5)].map { x, y in
            CGPoint(x: viewport.minX + viewport.width * x, y: viewport.minY + viewport.height * y)
        }
        let blocked = Outcome(status: "failed", stop: "occluded",
                              detail: "There is no clear page scroll point outside other controls. Try scrolling to a named item.")
        guard let point = points.first(where: { point in
            Self.onDisplay(point) && !excluded.contains(where: { $0.contains(point) })
        }) else { return blocked }
        clearPath(HandsPillPlacement.keepOut(target: CGRect(origin: point, size: .zero), path: [point], window: window))
        func samePage() -> Bool {
            keyboardWindow(bound) && windowFrame(bound) == window && owns(page, in: bound)
                && HandsAX.node(page)?.frame == frame
        }
        func surface() -> AXUIElement? {
            guard !gate.pillContains(point), menusNow(bound).isEmpty,
                  let hit = HandsAX.hit(at: point), owns(hit, in: bound) else { return nil }
            var current = hit
            for _ in 0..<64 {
                if CFEqual(current, page) { return hit }
                guard let item = HandsAX.node(current), !item.secure, !nested(item),
                      !["spinbutton", "slider", "combobox", "textbox", "searchbox"].contains(item.role),
                      let parent = HandsAX.parent(current) else { return nil }
                current = parent
            }
            return nil
        }
        // Chromium answers a hit test from its cache while asking the renderer
        // asynchronously. After a scroll, wait for two matching reads on this
        // same page before sampling content. No input is sent while waiting.
        guard var hit = surface() else { return blocked }
        let until = ProcessInfo.processInfo.systemUptime + 0.25
        while true {
            settle.wait(quiet: 0.035, cap: 0.06)
            guard gate.isRunning, !gate.recentInput, gate.observe().pauses == pauses else {
                return Outcome(status: "not_run", interrupted: true)
            }
            guard samePage() else { return changed }
            guard let next = surface() else { return blocked }
            if CFEqual(hit, next) { break }
            guard ProcessInfo.processInfo.systemUptime < until else {
                return Outcome(status: "failed", stop: "target_changed", detail: "The content under the scroll point did not settle.")
            }
            hit = next
        }
        func position(_ node: HandsNode) -> CGFloat? {
            guard let fresh = HandsAX.node(node.element), fresh.fingerprint == node.fingerprint,
                  HandsAX.isInside(node.element, page) else { return nil }
            return fresh.frame?.midY
        }
        let anchors = content.compactMap { item in position(item).map { (item, $0) } }
        guard !anchors.isEmpty else {
            return Outcome(status: "failed", stop: "not_visible", detail: "There is no readable page content to track. Try scrolling to a named item.")
        }
        let pixels = Int32(min(viewport.height * 0.85, 10000))
        guard let event = synthetic.scroll(at: point, pixels: down ? -pixels : pixels),
              samePage(), !gate.pillContains(point) else { return changed }
        // Mouse and wheel events need window-server hit testing. A PID alone
        // doesn't route a wheel event to the view under the point in Chrome.
        let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        guard HandsWindows.cover(at: point, in: rows, me: getpid(), window: bound.id, pid: bound.pid,
                                 companions: [], security: Self.protectedWindow) == .clear else { return blocked }
        guard let current = surface(), CFEqual(current, hit), keyboardWindow(bound) else {
            return Outcome(status: "failed", stop: "target_changed", detail: "The scroll point changed before dispatch. Nothing was sent.")
        }
        guard gate.isRunning, !gate.recentInput, gate.observe().pauses == pauses else {
            return Outcome(status: "not_run", interrupted: true)
        }
        post(event)
        let deadline = ProcessInfo.processInfo.systemUptime + 0.85
        var previous: [CGFloat?]?
        repeat {
            settle.wait(quiet: max(quiet, 0.06), cap: 0.2)
            guard gate.isRunning, gate.observe().pauses == pauses else { return Outcome(status: "unknown", interrupted: true) }
            guard samePage() else { return changed }
            let positions = anchors.map { position($0.0) }
            if previous == positions, zip(anchors, positions).contains(where: { anchor, position in
                guard let position else { return false }
                return down ? position < anchor.1 - 1 : position > anchor.1 + 1
            }) { return Outcome.read("scroll_changed") }
            previous = positions
        } while ProcessInfo.processInfo.systemUptime < deadline
        return Outcome(status: "failed", effect: "unverified", stop: "step_failed",
                       detail: "Could not verify page movement. Check whether the page is at its edge before continuing.")
    }

    /// A named scroll promises a usable row. Scroll only the target or its
    /// enclosing row, and check the same element inside every clipping viewport.
    private func reveal(_ target: HandsNode, in bound: Bound, settle: HandsSettle, quiet: TimeInterval) -> Outcome {
        struct Position {
            var visible = false
            var web = false
            var rect: CGRect?
            var action: AXUIElement?
            var bar: AXUIElement?
            var direction = 0
        }
        func inspect(afterReveal: Bool = false) -> Position? {
            guard owns(target.element, in: bound), let item = HandsAX.node(target.element),
                  item.fingerprint == target.fingerprint, var viewport = windowFrame(bound) else { return nil }
            var current = item
            var position = Position()
            var hidden = false
            for _ in 0..<64 {
                if CFEqual(current.element, bound.window) {
                    if let rect = item.frame, !rect.isEmpty, !hidden {
                        position.rect = rect
                        position.visible = viewport.contains(CGPoint(x: rect.midX, y: rect.midY))
                        if position.web {
                            // Chromium clips offscreen bounds to the viewport, even
                            // reporting a one-point strip for an unseen heading.
                            // Ask the renderer to reveal edge items before trusting them.
                            let edge = !viewport.insetBy(dx: 2, dy: 2).contains(rect)
                            position.visible = position.visible && rect.height > 1 && rect.width > 1
                                && (!edge || afterReveal && rect.height >= 8 && rect.width >= 8)
                        }
                    }
                    return position
                }
                if HandsAX.attribute(current.element, "AXHidden") as? Bool == true { hidden = true }
                if current.axRole == "AXWebArea" { position.web = true }
                if current.axRole == "AXScrollArea" || current.axRole == "AXWebArea" {
                    guard let frame = current.frame, !frame.isEmpty else { return nil }
                    viewport = viewport.intersection(frame)
                    if position.direction == 0, let rect = item.frame, !rect.isEmpty,
                       rect.midY < frame.minY || rect.midY >= frame.maxY {
                        position.direction = rect.midY < frame.minY ? -1 : 1
                        position.bar = HandsAX.related(current.element, kAXVerticalScrollBarAttribute)
                    }
                }
                if position.action == nil, (CFEqual(current.element, target.element) || ["AXRow", "AXCell"].contains(current.axRole)),
                   actions(current.element).contains("AXScrollToVisible") { position.action = current.element }
                guard let parent = HandsAX.parent(current.element), let node = HandsAX.node(parent) else { return nil }
                current = node
            }
            return nil
        }
        let failure = Outcome(status: "failed", stop: "not_visible")
        guard var position = inspect() else { return failure }
        if position.visible { return Outcome.read("target_visible") }
        let pauses = gate.observe().pauses
        let deadline = Date().addingTimeInterval(1.2)
        if let action = position.action, owns(action, in: bound), gate.isRunning {
            let sent = axDone(AXUIElementPerformAction(action, "AXScrollToVisible" as CFString))
            // A smooth reveal can continue after the first quiet interval.
            let until = Date().addingTimeInterval(0.75)
            repeat {
                settle.wait(quiet: max(quiet, 0.06))
                guard gate.isRunning, gate.observe().pauses == pauses else { return Outcome(status: "unknown", interrupted: true) }
                guard let next = inspect(afterReveal: sent), next.web == position.web else { return failure }
                if next.visible, !next.web || (position.visible && next.rect == position.rect) { return Outcome.read("target_visible") }
                position = next
            } while sent && Date() < until
        }

        if position.web { return failure }

        // Not every list implements AXScrollToVisible. Narrow the range of its
        // own scrollbar using the item's live position. Never scroll a sibling.
        guard let bar = position.bar, owns(bar, in: bound), settable(bar, kAXValueAttribute) else { return failure }
        var low = (HandsAX.attribute(bar, kAXMinValueAttribute) as? NSNumber)?.doubleValue ?? 0
        var high = (HandsAX.attribute(bar, kAXMaxValueAttribute) as? NSNumber)?.doubleValue ?? 1
        for _ in 0..<10 {
            guard Date() < deadline, let current = (HandsAX.attribute(bar, kAXValueAttribute) as? NSNumber)?.doubleValue,
                  current >= low, current <= high, low < high, let owner = position.bar, CFEqual(owner, bar),
                  owns(bar, in: bound), owns(target.element, in: bound), gate.isRunning else { return failure }
            if position.direction < 0 { high = current } else { low = current }
            let next = (low + high) / 2
            guard next.isFinite, next != current, gate.isRunning,
                  AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next)) == .success else { return failure }
            settle.wait(quiet: max(quiet, 0.04))
            guard gate.isRunning else { return Outcome(status: "unknown", interrupted: true) }
            guard let updated = inspect() else { return failure }
            if updated.visible { return Outcome.read("target_visible") }
            position = updated
        }
        return failure
    }

    private func scroll(_ by: String, in element: AXUIElement, settle: HandsSettle, quiet: TimeInterval) -> Outcome {
        var area: AXUIElement?
        HandsAX.walk(element, budget: 0.2) { node, _, _ in
            if node.axRole == "AXScrollArea" { area = node.element }
            return area == nil
        }
        guard let area, let bar = HandsAX.attribute(area, kAXVerticalScrollBarAttribute).map({ $0 as! AXUIElement }),
              settable(bar, kAXValueAttribute) else { return Outcome(status: "failed", stop: "step_failed", detail: "Nothing here scrolls through Accessibility.") }
        let current = (HandsAX.attribute(bar, kAXValueAttribute) as? NSNumber)?.doubleValue ?? 0
        let next: Double
        switch by {
        case "top": next = 0
        case "bottom": next = 1
        case "page_up": next = max(0, current - 0.25)
        default: next = min(1, current + 0.25)
        }
        AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next))
        settle.wait(quiet: quiet)
        let now = (HandsAX.attribute(bar, kAXValueAttribute) as? NSNumber)?.doubleValue
        return Outcome.read(now != nil && now != current ? "value_changed" : nil, otherwise: "unverified")
    }
}

/// Settles on what the app says changed: an AXObserver on the app, its notifications counted on this
/// thread's run loop. A step is settled once the app has been quiet for a moment (capped).
final class HandsSettle {
    private var observer: AXObserver?
    private var count = 0
    private var last = Date.distantPast
    private var mark = 0
    private let pid: pid_t
    private static let notifications = [
        kAXValueChangedNotification, kAXFocusedUIElementChangedNotification, kAXWindowCreatedNotification,
        kAXUIElementDestroyedNotification, kAXTitleChangedNotification, kAXSelectedChildrenChangedNotification,
        "AXSheetCreated", kAXLayoutChangedNotification, kAXMenuOpenedNotification, kAXCreatedNotification,
        kAXSelectedTextChangedNotification,
    ]

    init(pid: pid_t) { self.pid = pid }

    func begin() {
        // The sample form serves Accessibility on this same main thread.
        // As with menu tracking, do not subscribe the app to its own AX
        // notifications. The bounded run-loop wait and readback still apply.
        if pid != getpid(), observer == nil {
            var made: AXObserver?
            let callback: AXObserverCallback = { _, _, _, info in
                guard let info else { return }
                let settle = Unmanaged<HandsSettle>.fromOpaque(info).takeUnretainedValue()
                settle.count += 1
                settle.last = Date()
            }
            if AXObserverCreate(pid, callback, &made) == .success, let made {
                let app = AXUIElementCreateApplication(pid)
                let me = Unmanaged.passUnretained(self).toOpaque()
                for name in Self.notifications { AXObserverAddNotification(made, app, name as CFString, me) }
                CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(made), .defaultMode)
                observer = made
            }
        }
        pump(0)
        mark = count
    }

    var changed: Bool { count > mark }

    private func pump(_ seconds: TimeInterval) {
        CFRunLoopRunInMode(.defaultMode, max(0, seconds), true)
    }

    /// Waits until the app has been quiet for `quiet` seconds, at most a short cap.
    func wait(quiet: TimeInterval, cap: TimeInterval = 0.9) {
        let start = Date()
        let end = start.addingTimeInterval(cap)
        while Date() < end {
            pump(0.01)
            let since = Date().timeIntervalSince(max(last, start))
            if since >= quiet { break }
        }
    }

    func end() {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode) }
        observer = nil
    }
}

/// The stop backstop while a plan runs: ⌃⌥⌘. stops it even when the takeover tap is unavailable.
/// Registered only while a plan is running, so it never holds a shortcut otherwise.
@MainActor
enum HandsStopHotKey {
    static let id: UInt32 = 0xF0E1
    static let label = "⌃⌥⌘."

    static func register(_ handler: @escaping () -> Void) {
        HotKeys.shared.register(id: id, keyCode: UInt32(kVK_ANSI_Period), modifiers: UInt32(controlKey | optionKey | cmdKey), handler)
    }

    static func unregister() { HotKeys.shared.unregister(id: id) }
}
