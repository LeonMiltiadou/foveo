import AppKit
import ApplicationServices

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
    let refs = HandsRefs()
    let refsLock = NSLock()
    private let lookQueue = DispatchQueue(label: "foveo.hands.mac.look", qos: .userInitiated)
    private let runQueue = DispatchQueue(label: "foveo.hands.mac.run", qos: .userInitiated)
    let mailbox = Mailbox()
    /// False in tests and in Foveo Dev: no takeover tap and no synthetic events, Accessibility only.
    let liveInput: Bool
    /// Context and pop-up menus opening in the bound app, so one Foveo opened is always found.
    let menuWatch = HandsMenuWatch()
    /// Tests can intercept tagged events. Only the isolated CI browser fixture
    /// forwards pointer events, after checking the exact window and page.
    var inputOverride: ((CGEvent, pid_t?) -> Void)?

    /// Real input may go out: live input with Accessibility granted, or the lab's stand-in.
    var canPost: Bool { inputOverride != nil || (liveInput && AXIsProcessTrusted()) }

    /// Posts one tagged event, to a process when given.
    func post(_ event: CGEvent, pid: pid_t? = nil) {
        if let inputOverride {
            synthetic.stamp(event)
            inputOverride(event, pid)
        } else {
            synthetic.post(event, pid: pid)
        }
    }

    /// A short beat for the pill before dispatch, then wait for AX to go quiet.
    static let stepDwell: TimeInterval = 0.02
    static let settleQuiet: TimeInterval = 0.05

    /// The session bar. Main thread only: facts go to it through `report`.
    @MainActor weak var session: HandsSession?
    /// Tidy desktop: the windows this session opened.
    let desktop: HandsDesktop
    /// The person's "Pause new plans" in the bar: the next plan starts paused.
    let holdNext = HandsAtomic(0)
    /// Explicit handback state so Secure Event Input in one app (e.g. a Safari password box)
    /// keeps password protection ironclad without trapping `open <otherApp>` or `hands_end_session`.
    enum HandbackState: Equatable {
        case none
        case secureInput(pid: pid_t?, app: String, bundle: String)
        case secureField(windowID: CGWindowID, app: String)
    }

    var handbackState: HandbackState = .none
    /// Set while the person has the Mac, with the gate's count of that moment (see `HandsHold`).
    var hold: (saved: HandsHold, pauses: Int64)?
    var driverOnly: Bool { policyStore?.policy.string("clients") == "driver-only" }
    /// Whether the person's touch can be seen. Overridable in tests, as is the screen.
    func canWatch() -> Bool { watchOverride?() ?? (!liveInput || takeover.start()) }
    var watchOverride: (() -> Bool)?
    var screenLocked: () -> Bool = {
        // Locked, or another person's turn at this Mac.
        let session = CGSessionCopyCurrentDictionary() as? JSONObject
        return session?["CGSSessionScreenIsLocked"] as? Bool == true || session?["kCGSSessionOnConsoleKey"] as? Bool == false
    }
    /// 1 from going to sleep until waking: a first plan in between would find nobody there.
    let asleep = HandsAtomic(0)
    var handingBack: Bool {
        get { handbackState != .none }
        set {
            if !newValue { handbackState = .none }
            else if handbackState == .none { handbackState = .secureField(windowID: 0, app: "") }
        }
    }
    /// Overridable in tests so secure-input handling can be verified deterministically without live macOS state.
    var secureInputProvider: () -> (active: Bool, owner: HandsGuard.SecureInputOwner?) = {
        let active = HandsGuard.secureInputOn
        return (active, active ? HandsGuard.secureInputOwner() : nil)
    }
    var isSecureInputActive: Bool { secureInputProvider().active }
    func currentSecureInputOwner() -> HandsGuard.SecureInputOwner? {
        let status = secureInputProvider()
        return status.active ? status.owner : nil
    }
    var sessionWork: ReturnWindow?
    /// Sessions ended so far, and that count when the running plan began (both under `stateLock`, with
    /// `current`, so an End and a plan starting are always one before the other): see `report`.
    var ends = 0
    var planEnds = 0
    let sessionQueue = DispatchQueue(label: "foveo.hands.mac.session", qos: .userInitiated)
    /// Taken before the first bind, even if that bind switches Spaces. Never
    /// substitute another window of the same app, or a matching title.
    var sessionBackTo: ReturnWindow?
    var capturedOrigin = false
    var mayReturn = false
    /// The lab can exercise focus between its own allowlisted windows only.
    var labWindowFocus = false
    /// What the bar last said, for the hub's session commands.
    private(set) var sessionMirror: JSONObject = ["state": "off"]
    /// The last open: whether its app was launched by it, and the windows there before it.
    var openedFresh = [pid_t: Bool]()
    var openedBefore = Set<CGWindowID>()
    /// Whether this executor tucks windows away: on the person's real desktop only with live input, and always
    /// with a stand-in desktop (tests) or in the lab host.
    var tidies: Bool
    /// Ask-first apps the person allowed in the pill this session, by bundle id.
    var allowedApps = Set<String>()
    /// Apps a decider allowed for the plan running now (a decider answers for one plan, never the session).
    var decidedApps = Set<String>()
    var runApproval = ""
    var runTrustMode = "promptless"
    var pauseSentForPlan: String?
    /// Latest sanitized inline steer note from Pause/Skip during the active plan.
    var pendingUserNote: String?
    // Confined to the serial run queue. Only the first handoff inherits an existing deadline.
    var decisionTimeout: TimeInterval = 120
    var handoffDeadline: Date?
    var scopedQuestions = false
    /// Chromium browsers and Electron apps Foveo switched AXManualAccessibility on in this session, and when. Each
    /// is switched off again when the session ends. An app Foveo found already on is never listed: something else
    /// (VoiceOver, another tool) turned it on, and it stays as it was.
    var chromiumWoken = [pid_t: Date]()
    /// Apps looked at this session: whether each is a Chromium shell, so each is checked once.
    var chromiumChecked = [pid_t: Bool]()
    struct Picture {
        let id = UUID().uuidString
        let map: HandsShot.ImageMap
    }

    /// Refs share a counter, but each preview is about one window. Looking at a
    /// different document must not change this one's hash or replace its map.
    struct Observation {
        let pid: pid_t
        let window: AXUIElement
        let size: CGSize?
        let generation: Int
        var picture: Picture?
        var panel: SavePanel?
        var attachedSheet: AttachedSheet?
        var history = [HandsRevision]()

        func matching(_ bound: Bound) -> Observation? {
            pid == bound.pid && CFEqual(window, bound.window) ? self : nil
        }
    }
    var visualEpoch = 0
    var receivers = [Receiver]()
    var observations = [CGWindowID: Observation]()
    var pointerFrame: CGRect?
    var pointerSignature: [String]?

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
    var stepImageMap: HandsShot.ImageMap??
    /// A selection the plan made itself, current as the step starts: a key that types over it may shorten the text.
    var stepSelection: SelectionMark?
    /// Waking a Chromium app and putting it back to sleep at session end never interleave.
    let chromiumLock = NSLock()
    var current: String?
    var earlyStop = [String: String]()
    let stateLock = NSLock()
    var finderEditor: FinderEditor?
    private var chromeHandsCheck: (@Sendable () -> Bool)?
    private(set) var policyStore: HandsPolicyStore?

    /// Whether Foveo for Chrome is connected as a browser executor: only then are Chromium windows its alone.
    func setChromeHands(_ check: (@Sendable () -> Bool)?) { stateLock.withLock { chromeHandsCheck = check } }
    /// Never with driver-only, where tabs are refused and Chrome's windows are ordinary Mac windows.
    var chromeHands: Bool { (stateLock.withLock { chromeHandsCheck })?() == true && !driverOnly }

    /// The policy, for the deny and ask lists when a plan opens an app the hub never saw.
    func setPolicy(_ store: HandsPolicyStore?) {
        stateLock.withLock { policyStore = store }
        // What paused a plan goes to the same local audit log, so a pause nobody meant can be looked into.
        gate.setDebugLog(store.map { store in { @Sendable line in store.log(line) } })
        if let store { restoreHold(from: store) }
    }
    var policy: JSONObject { stateLock.withLock { policyStore }?.policy ?? [:] }

    func effectiveTrustMode(_ explicit: String? = nil) -> String {
        if let explicit, ["promptless", "confirm_risky", "strict"].contains(explicit) { return explicit }
        let fromRun = stateLock.withLock { current != nil ? runTrustMode : nil }
        if let fromRun, ["promptless", "confirm_risky", "strict"].contains(fromRun) { return fromRun }
        return HandsRules.trustMode(of: policy)
    }

    static let stepFinishedKeys: Set<String> = [
        "status", "effect", "ms", "route", "ref_now", "evidence", "verification", "closed", "hit", "reason", "target", "user_note",
    ]

    func emitStepFinished(planId: String, step n: Int, verb: String, entry: JSONObject) {
        var finished: JSONObject = ["kind": "step.finished", "plan_id": planId, "step": n, "do": verb]
        for (key, value) in entry where Self.stepFinishedKeys.contains(key) { finished[key] = value }
        sink?.event(finished)
    }

    /// Finds and opens apps and URLs. The real one refuses while there is no live input.
    var opener: HandsOpener

    init(liveInput: Bool, desktop: HandsDesktopSystem = HandsDesktopMac()) {
        self.liveInput = liveInput
        tidies = liveInput || !(desktop is HandsDesktopMac)
        takeover = HandsTakeover(gate: gate)
        opener = .workspace(live: liveInput)
        self.desktop = HandsDesktop(system: desktop)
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
        gate.setOnTaken { [weak self] why in self?.sessionQueue.async { self?.takenOver(why) } }
    }

    // MARK: Mailbox: decisions from the hub and answers from the pill

    final class Mailbox: @unchecked Sendable {
        private let condition = NSCondition()
        private var pending: (step: Int, id: String?)?
        private var decision: String?
        private var answer: String?
        private var answerNote: String?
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
                answerNote = nil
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

        func answer(_ value: String, question id: UUID? = nil, note: String? = nil) {
            condition.withLock {
                guard asking, answer == nil, id == nil || id == question else { return }
                answer = value
                answerNote = HandsRules.sanitizeUserNote(note)
                asking = false
                condition.broadcast()
            }
        }

        func takeAnswerNote() -> String? {
            condition.withLock {
                defer { answerNote = nil }
                return answerNote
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

        func reset() { condition.withLock { pending = nil; decision = nil; answer = nil; answerNote = nil; asking = false } }
    }

    // MARK: Pill buttons (main thread)

    /// The run loop notices the pause and reports it, whoever caused it.
    func invalidateLooks() {
        stateLock.withLock {
            visualEpoch += 1
            for key in Array(observations.keys) { observations[key]?.history.removeAll() }
        }
    }

    func pausePressed() { gate.pauseByYou(.pill) }
    func resumePressed(note: String? = nil) {
        let clean = HandsRules.sanitizeUserNote(note)
        if gate.current == .taken {
            return sessionQueue.async { [self] in
                // Say why on the bar, since nothing else moves there.
                if let why = resumeHold()["refused"] as? String, gate.current == .taken { report(.takenOver(Self.stillYours[why] ?? Self.yours, byYou: true)) }
            }
        }
        // Resume lets new plans run too, whether or not one is waiting here.
        stateLock.withLock {
            holdNext.value = 0
            handbackState = .none
            if let clean { pendingUserNote = clean }
        }
        report(.holdNewPlans(false))
        // No plan to resume (a handback, or a plan that already ended): the bar goes back to the agent.
        guard gate.resume() else { return report(.resumed) }
        mailbox.pauseEnded()
        // If no run loop is holding in holdWhilePaused(), emit plan.resumed directly. Otherwise holdWhilePaused()
        // emits it synchronously before dispatching the next step so events arrive in strict order.
        if stateLock.withLock({ current == nil }) { resumed() }
    }
    func stopPressed(note: String? = nil) {
        if let clean = HandsRules.sanitizeUserNote(note) {
            stateLock.withLock { pendingUserNote = clean }
        }
        gate.stop(byYou: true, .pill)
        mailbox.answer("stop", note: note)
        invalidateLooks()
    }
    func sendNotePressed(_ raw: String) {
        guard let clean = HandsRules.sanitizeUserNote(raw) else { return }
        let activePlanId = stateLock.withLock { () -> String? in
            pendingUserNote = clean
            return current
        }
        if let activePlanId {
            sink?.event(["kind": "plan.paused", "plan_id": activePlanId, "user_note": clean])
        }
        gate.stop(byYou: true, .pill)
        mailbox.answer("stop", note: clean)
        invalidateLooks()
    }
    func answerPressed(_ answer: String, question: UUID? = nil, note: String? = nil) {
        guard gate.current == .asking, ["allow", "skip", "stop", "deny"].contains(answer) else { return }
        mailbox.answer(answer, question: question, note: note)
    }
    func jumpToWindowPressed() {
        sessionQueue.async { [self] in
            guard liveInput, let work = stateLock.withLock({ sessionWork }) else { return }
            NSRunningApplication(processIdentifier: work.pid)?.activate(options: [])
            Self.onOwner(work.pid) {
                _ = AXUIElementPerformAction(work.element, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(work.element, kAXMainAttribute as CFString, kCFBooleanTrue)
            }
        }
    }
    func emitTrail(_ trail: HandsActionTrail) {
        DispatchQueue.main.async { [weak self] in
            self?.session?.showTrail(trail)
        }
    }
    /// The global stop shortcut, the backstop when the tap is not available.
    func hotkeyStop() {
        gate.stop(byYou: true, .hotkey)
        invalidateLooks()
    }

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
                if handback && from == ends && handbackState == .none {
                    handbackState = .secureField(windowID: 0, app: "")
                }
            case .secureInputHandback(let app, _):
                from = planEnds
                if from == ends {
                    if case .secureInput = handbackState { }
                    else { handbackState = .secureInput(pid: nil, app: app, bundle: "") }
                }
            case .acting, .asking, .paused, .activeWindow, .stepLog: from = planEnds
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
            if let handback = event["handback"] { sessionMirror["handback"] = handback }
        }
        let hold = stateLock.withLock { self.hold?.saved.json }
        if event.string("state") == "ended", event.string("by") == "agent" { return }
        var update = event
        if personBusy { update["person_busy"] = true }
        if let hold, event.string("state") == "paused" { update["hold"] = hold }
        if !["ended", "off"].contains(event.string("state")) {
            let opened = openedWindowsSummary()
            if !opened.isEmpty { update["opened_windows"] = opened }
            if let secure = secureInputStatusSummary() { update["secure_input"] = secure }
        }
        sink?.event(update)
    }

    /// Auto-clears a `secure_input` handback once macOS Secure Event Input is no longer active
    /// (for example after leaving or closing Safari), transitioning the session bar out of `.paused`.
    @discardableResult
    func clearSecureInputHandbackIfInactive() -> Bool {
        guard !isSecureInputActive else { return false }
        let cleared = stateLock.withLock { () -> Bool in
            guard case .secureInput = handbackState else { return false }
            handbackState = .none
            if sessionMirror.string("state") == "paused",
               sessionMirror.string("handback") == "secure_input" {
                sessionMirror["state"] = "thinking"
                sessionMirror.removeValue(forKey: "handback")
            }
            return true
        }
        if cleared { report(.secureInputCleared) }
        return cleared
    }

    var personBusy: Bool { [.pausedByYou, .taken].contains(gate.current) || holdNext.value != 0 || gate.recentInput }

    /// Structured summary of active Secure Event Input for status/diagnostics (wired into schema in Wave 3).
    func secureInputStatusSummary() -> JSONObject? {
        let status = secureInputProvider()
        guard status.active else { return nil }
        var info: JSONObject = ["active": true]
        if let owner = status.owner {
            if !owner.app.isEmpty { info["app"] = HandsAX.clean(owner.app, 80) }
            info["pid"] = Int(owner.pid)
            if !owner.bundle.isEmpty { info["bundle"] = owner.bundle }
            if owner.inferredFromFrontmost { info["inferred"] = true }
        } else if case .secureInput(let pid, let app, let bundle) = stateLock.withLock({ handbackState }) {
            if !app.isEmpty { info["app"] = HandsAX.clean(app, 80) }
            if let pid { info["pid"] = Int(pid) }
            if !bundle.isEmpty { info["bundle"] = bundle }
        }
        return info
    }

    /// Reconciles live windows and returns the session's tracked opened/launched windows inventory.
    /// Pass `limit: nil` when internal callers need full counts/filtering before serializing at most 100 items.
    func openedWindowsSummary(limit: Int? = 100) -> [JSONObject] {
        desktop.reconcile(desktop.system.windows())
        let listed = HandsWindows.list()
        let byID = Dictionary(listed.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let source = limit.map { Array(desktop.openedWindows.prefix($0)) } ?? desktop.openedWindows
        return source.map { entry in
            let live = byID[entry.id]
            let appName = !entry.app.isEmpty ? entry.app
                : (live?.app.isEmpty == false ? live!.app : (NSRunningApplication(processIdentifier: entry.pid)?.localizedName ?? ""))
            let title = !entry.title.isEmpty ? entry.title : (live?.title ?? "")
            var row: JSONObject = [
                "id": "window:\(entry.id)",
                "pid": Int(entry.pid),
                "bundle": entry.bundle,
                "origin": entry.origin.rawValue,
            ]
            if !appName.isEmpty { row["app"] = String(appName.prefix(200)) }
            if !title.isEmpty { row["title"] = String(title.prefix(300)) }
            if desktop.isDirtyByAgent(entry.id) {
                row["dirty"] = true
            } else if let dirty = desktop.system.isDirty(entry) {
                row["dirty"] = dirty
            }
            return row
        }
    }

    func sessionResult() -> JSONObject {
        clearSecureInputHandbackIfInactive()
        desktop.reconcile(desktop.system.windows())
        var out = stateLock.withLock { sessionMirror }
        if let hold = stateLock.withLock({ self.hold?.saved.json }) { out.merge(["state": "paused", "handback": "taken_over", "hold": hold] as JSONObject) { $1 } }
        out["person_busy"] = personBusy
        let opened = openedWindowsSummary(limit: nil)
        if !opened.isEmpty {
            out["agent_windows"] = opened.count
            out["opened_windows"] = Array(opened.prefix(100))
        }
        if let secure = secureInputStatusSummary() {
            out["secure_input"] = secure
        }
        return out
    }

    /// Only the person can end a running or paused plan (or an explicit secure-field handback).
    /// Secure Event Input in a browser/app never blocks `hands_end_session`. Nil means cleanup was refused.
    @discardableResult
    func endSession(by: HandsSessionEndedBy, tidy: String? = nil) -> JSONObject? {
        // One locked step, against a plan registering (`run`): a plan registered before it is stopped; one that
        // registers after it is new work, and everything it reports reaches the bar after this end. The
        // person's yes to an ask-first app lasts for this session only.
        let closing = stateLock.withLock { () -> (ReturnWindow?, ReturnWindow?, Bool, Int)? in
            if by == .agent || by == .idle {
                let blockedBySecureField: Bool = {
                    if case .secureField = handbackState { return true }
                    return false
                }()
                guard current == nil, holdNext.value == 0, !blockedBySecureField, gate.current != .taken else { return nil }
            }
            if current != nil {
                gate.stop(byYou: true, .pill)
                mailbox.answer("stop")
            }
            holdNext.value = 0
            handbackState = .none
            // A running plan closes the gate itself as it ends; after this, no takeover outlives the session.
            let taken = gate.current == .taken
            if current == nil {
                gate.end()
                takeover.stop()
            }
            if hold != nil { HandsHold.save(nil, to: policyStore) }
            hold = nil
            ends += 1
            receivers.removeAll()
            visualEpoch += 1
            finderEditor = nil
            sessionMirror = ["state": "ended"]
            allowedApps.removeAll()
            DispatchQueue.main.async { [weak self] in self?.session?.report(.end(by: by)) }
            let saved = (sessionBackTo, sessionWork, mayReturn && !taken && !gate.isPaused && !gate.isStopped, ends)
            sessionBackTo = nil
            capturedOrigin = false
            sessionWork = nil
            mayReturn = false
            return saved
        }
        guard let (origin, work, permitted, generation) = closing else { return nil }
        if by != .handsOff, permitted, let origin, let work {
            _ = transfer(from: work, to: origin) {
                self.stateLock.withLock { self.ends == generation && self.current == nil } && !self.gate.recentInput
            }
        }
        let openedBeforeEnd = openedWindowsSummary(limit: nil)
        let (hidden, closeReport) = desktop.endWithReport(tidy: tidy)
        menuWatch.stop(forget: true)
        sleepChromium()
        stateLock.withLock { observations.removeAll() }
        let returned = origin.map(isFront) ?? false
        var result: JSONObject = ["state": "ended", "hidden": hidden, "returned": returned]
        if let closeReport {
            result["closed"] = closeReport.closed.prefix(100).map(\.json)
            result["skipped_unsaved"] = closeReport.skippedUnsaved.prefix(100).map(\.json)
            let closedIDs = Set(closeReport.closed.map { "window:\($0.id)" })
            let remainingOpened = openedBeforeEnd.filter { !closedIDs.contains($0.string("id")) }
            if !remainingOpened.isEmpty { result["opened_windows"] = Array(remainingOpened.prefix(100)) }
        } else if !openedBeforeEnd.isEmpty {
            result["opened_windows"] = Array(openedBeforeEnd.prefix(100))
        }
        if !returned {
            if origin == nil { result["return_reason"] = "No safe starting window was available." }
            else if !permitted || gate.recentInput || by == .handsOff {
                result["return_reason"] = "Focus was left alone after a stop, handoff or change of activity."
            } else if work == nil { result["return_reason"] = "No work window was available to switch back from." }
            else { result["return_reason"] = "The work window lost focus or the original window could not be restored safely." }
        }
        return result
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
    func noteUse(_ bound: Bound, acting: Bool = true) {
        if acting { recordWork(bound) }
        if desktop.window(bound.id)?.pid != bound.pid {
            desktop.register(bound.id, pid: bound.pid, bundle: bound.bundle, origin: .borrowed, app: bound.app, title: bound.title)
        } else {
            desktop.used(bound.id, app: bound.app, title: bound.title)
        }
    }

    /// Keeps the session's windows within the budget, never touching the one the plan works in.
    func tidyDesktop(keep: Bound?) {
        guard tidies else { return }
        desktop.enforce(keep: keep.map { [$0.id] } ?? [])
    }

    var planId: String? { stateLock.withLock { current } }
    /// A plan is running.
    var isBusy: Bool { planId != nil }

    func paused(byYou: Bool) {
        guard let planId else { return }
        invalidateLooks()
        let shouldSend = stateLock.withLock { () -> Bool in
            guard pauseSentForPlan != planId else { return false }
            pauseSentForPlan = planId
            return true
        }
        if shouldSend, byYou { sink?.event(["kind": "human.took_over", "plan_id": planId, "reason": gate.lastReason.text]) }
        report(.paused(byYou: byYou))
    }

    func flushResumedIfNeeded(planId: String) {
        let (needed, note) = stateLock.withLock { () -> (Bool, String?) in
            guard pauseSentForPlan == planId else { return (false, nil) }
            pauseSentForPlan = nil
            return (true, pendingUserNote)
        }
        if needed {
            var event: JSONObject = ["kind": "plan.resumed", "plan_id": planId]
            if let note { event["user_note"] = note }
            sink?.event(event)
        }
    }

    private func resumed() {
        guard let planId else { return }
        flushResumedIfNeeded(planId: planId)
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
                    invalidateLooks()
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
                reply(id) { try whileFree { try look(command["input"] as? JSONObject ?? [:], agent: command["agent"] as? String, session: session, revisionScope: command["revision_scope"] as? String) } }
            }
        case "preview":
            lookQueue.async { [self] in reply(id) { try whileFree { try preview(command["plan"] as? JSONObject ?? [:], agent: command["agent"] as? String, routes: command["routes"] as? Bool == true, trustMode: command["trust_mode"] as? String) } } }
        case "run":
            runQueue.async { [self] in reply(id) { try run(command) } }
        case "session":
            if command.string("op") == "resume" {
                sessionQueue.async { [self] in reply(id) { resumeHold(command.string("hold")) } }
            } else if command.string("op") == "settle" {
                // Behind any run it was given, so the answer means that run is over.
                runQueue.async { [self] in reply(id) { sessionResult() } }
            } else if command.string("op") == "hand_over" {
                gate.handsOver = driverOnly
                gate.take(.password)
                reply(id) { sessionResult() }
            } else if command.string("op") == "press_pause" {
                // Only with driver-only, where the person can press Resume from an app too.
                gate.handsOver = driverOnly
                if gate.handsOver { pausePressed() }
                // Behind their hold, so the answer carries it.
                sessionQueue.async { [self] in
                    reply(id) { sessionResult().merging(["pressed": stateLock.withLock { hold != nil }] as JSONObject) { $1 } }
                }
            } else if command.string("op") == "press_end" {
                endPressed()
                sessionQueue.async { [self] in reply(id) { ["state": "ended", "pressed": true] } }
            } else if command.string("op") == "end" {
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

    func reply(_ id: String, _ work: () throws -> JSONObject) {
        do { sink?.result(["command_id": id, "ok": true, "result": try work()]) }
        catch let failure as Failure { sink?.result(["command_id": id, "ok": false, "error": String(failure.code.prefix(64))]) }
        catch { sink?.result(["command_id": id, "ok": false, "error": "executor_error"]) }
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
}
