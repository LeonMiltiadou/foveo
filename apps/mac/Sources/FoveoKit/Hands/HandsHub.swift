import Foundation

/// The thin Hands hub, served from the Swift `LocalHub` through its route provider seam. It mirrors the
/// Node hub's state machine line for line: it validates envelopes, applies policy, relays plans to an
/// executor (the in-process Mac executor, or any long-poll executor such as the Chrome extension),
/// holds decisions, streams events and keeps the audit log. It never interprets a step.
///
/// Everything here runs on one serial queue. Routes that answer at once take it synchronously from the
/// hub queue; routes that wait (look, plans, polls) park their connection and complete it later.
final class HandsHub: HubRouteProvider, @unchecked Sendable {
    let policy: HandsPolicyStore
    let tokens: HandsTokens
    private let queue = DispatchQueue(label: "foveo.hands.hub")
    private let key = DispatchSpecificKey<Bool>()

    private var seq = 0
    private var ring = [Event]()
    private var subscribers = [ObjectIdentifier: Subscriber]()
    private var executors = [String: Executor]()
    private var executorOrder = [String]()
    private var pending = [String: Pending]()
    private var plans = [String: Plan]()
    private var planOrder = [String]()
    private var requests = [String: (bodyHash: String, planId: String, at: Date)]()
    private var requestOrder = [String]()
    private var decisions = [String: DecisionRecord]()
    private var active: Plan?
    private var lastProof: (id: String, fields: JSONObject)?
    private var lastPrune = Date.distantPast
    private var sweeper: DispatchSourceTimer?
    /// What the Mac's session bar last said, from its session.state events.
    private var endingSession = false
    private var session: JSONObject?
    /// When the person last took the Mac over, or since when a Mac has been here to say so. It outlives their Resume, so a caller can tell its last look is from before.
    private var lastTakeoverAt = HandsClock.now()
    /// The last hold, and whose session it was in. It outlives the Resume, so an app that saw neither can still tell.
    private var lastHold: (id: String, by: String?)?
    /// Until when the person's End holds new work back.
    private var cooldownUntil = Date.distantPast
    private var lastEnabled: Bool?
    /// The MCP client that called last, or the wrapper's caller, named in the session bar.
    private var agent: String?
    /// With driver-only: whose the Mac is, from its first move until the session ends.
    private var owner: Caller?
    /// The owner's run, until the Mac's word on that very run: it stays theirs until then, whatever a late report says.
    /// `ends` when its session was reported over meanwhile.
    private var doubt: (plan: Plan, ends: Bool)?
    private var settling = false

    /// After the person ends a session in the bar (or turns Hands off), new work waits this long for them.
    static let sessionCooldown: TimeInterval = 120
    static let sessionEndedContext = "The person ended the Hands session. Ask them before starting again."
    private let sessionTouchMs = 5_000

    /// What hands_run and hands_look answer while the person's End holds: the same on both hubs.
    static func sessionEndedBody(remainingMs: Int) -> JSONObject {
        ["ok": false, "error": "session_ended", "status": "stopped_by_user", "reason": "session_ended", "steps": [Any](),
         "context": sessionEndedContext, "retry_after_ms": max(0, remainingMs)]
    }

    static let pollParkMs = HandsRules.limit("pollParkMs")
    static let executorStaleMs = pollParkMs + 10_000
    /// Foveo for Chrome's executor token, minted when the person turns Hands on in its popup.
    static let chromeLabel = "Foveo for Chrome"
    static let chromeTokenTtlMs = 30 * 86_400_000
    var commandTimeoutMs = 10_000
    var runTimeoutMs = 10 * 60_000
    var stopConfirmMs = 5_000
    /// With driver-only a plan stops this long after its caller last asked about it.
    private let callerQuietMs = 5_000
    /// So a waiting caller gets its answer with time to ask again.
    private let callerWaitMs = 3_000
    private let maxPlans = 64
    private let maxRequests = 4096
    private let requestTTL: TimeInterval = 24 * 3600
    private let maxSubscribers = 32
    private let maxExecutors = 8

    /// Called on the hub's queue whenever something the HUD or Settings shows has changed.
    var onChange: (@Sendable () -> Void)?

    init(directory: URL, store: LocalInboxStore) {
        policy = HandsPolicyStore(directory: directory)
        tokens = HandsTokens(policy: policy, store: store)
        queue.setSpecific(key: key, value: true)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in self?.sweepExecutors() }
        timer.resume()
        sweeper = timer
    }

    deinit {
        sweeper?.cancel()
        toolsWatch?.cancel()
    }

    // MARK: Tool list changes

    private var toolsWatch: DispatchSourceTimer?
    private var toolsObservers = [@Sendable () -> Void]()
    private var lastToolsVisible: Bool?

    /// Watches `hands.json` (one cached stat a second) and calls `changed` when the Hands tools come or go,
    /// so the hub can send `notifications/tools/list_changed`. Also checked at once by `checkTools()`.
    func observeTools(_ changed: @escaping @Sendable () -> Void) {
        sync {
            toolsObservers.append(changed)
            if lastToolsVisible == nil { lastToolsVisible = toolsVisible }
            guard toolsWatch == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(250))
            timer.setEventHandler { [weak self] in self?.checkToolsOnQueue() }
            timer.resume()
            toolsWatch = timer
        }
    }

    /// Notices a Hands on/off flip now rather than on the next tick.
    func checkTools() { async { self.checkToolsOnQueue() } }

    /// A client was just served a list taken between two ticks. Move the baseline to what it saw, telling
    /// everyone else if that differs, so a later flip back is never missed.
    func servedTools(handsVisible: Bool) {
        async {
            guard let last = self.lastToolsVisible, last != handsVisible else { return }
            self.lastToolsVisible = handsVisible
            for observer in self.toolsObservers { observer() }
        }
    }

    private func checkToolsOnQueue() {
        let visible = toolsVisible
        guard let last = lastToolsVisible, last != visible else { lastToolsVisible = visible; return }
        lastToolsVisible = visible
        for observer in toolsObservers { observer() }
    }

    /// Runs on the hub's queue and waits for it. Never call from inside it.
    func sync<T>(_ work: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: key) == true { return try work() }
        return try queue.sync(execute: work)
    }

    func async(_ work: @escaping () -> Void) { queue.async(execute: work) }

    func close() {
        sync {
            sweeper?.cancel()
            toolsWatch?.cancel()
            toolsWatch = nil
            toolsObservers.removeAll()
            for sub in subscribers.values { sub.stream.close() }
            subscribers.removeAll()
            for ex in executors.values { ex.takeParked()?(nil) }
            for (_, item) in pending {
                item.timer?.cancel()
                item.done(.failure(HandsError(503, "hub_closed")))
            }
            pending.removeAll()
            for decision in decisions.values { decision.timer?.cancel() }
        }
    }

    // MARK: Types

    struct Event {
        let seq: Int
        let kind: String
        let time: String
        let data: JSONObject
    }

    final class Subscriber {
        let stream: HubEventStream
        let decider: Bool
        let valid: () -> Bool
        init(stream: HubEventStream, decider: Bool, valid: @escaping () -> Bool) {
            self.stream = stream
            self.decider = decider
            self.valid = valid
        }
    }

    /// Whose call it is, as a wrapper names it: one of its chats or tasks.
    struct Caller {
        let id: String
        var name: String?
        var json: JSONObject { name.map { ["id": id, "name": $0] } ?? ["id": id] }

        /// `?caller=<id>&caller_name=<what the person calls it>`
        init?(_ url: URLComponents) throws {
            func value(_ key: String) -> String? { url.queryItems?.first { $0.name == key }?.value }
            guard let id = value("caller") else { return nil }
            guard id.wholeMatch(of: #/[A-Za-z0-9_.:\-]{1,128}/#) != nil else {
                throw HandsError(400, "invalid_caller", "caller is 1 to 128 letters, digits, or _ . : -")
            }
            self.id = id
            name = HandsRules.sanitizeUserNote(value("caller_name")).map { String($0.prefix(100)) }
        }
    }

    final class Executor {
        let key: String
        let id: String
        var label: String
        let surface: String
        var connected = false
        var lastSeen = Date()
        var queue = [JSONObject]()
        var parked: ((JSONObject?) -> Void)?
        /// Which poll is parked, so an older poll ending never cancels a newer one.
        var parkedToken: UUID?
        var targets = [JSONObject]()
        var busyUntil = Date.distantPast
        /// The in-process Mac executor: commands go straight to it, never over HTTP.
        var local: HandsLocalExecutor?

        init(key: String, id: String, label: String, surface: String) {
            self.key = key
            self.id = id
            self.label = label
            self.surface = surface
        }

        var liveTargets: [JSONObject] { local?.targets() ?? targets }

        func takeParked() -> ((JSONObject?) -> Void)? {
            let taken = parked
            parked = nil
            parkedToken = nil
            return taken
        }
    }

    struct Pending {
        let command: JSONObject
        let executor: String
        let done: (Result<JSONObject, HandsError>) -> Void
        var timer: DispatchWorkItem?
    }

    final class Plan {
        let planId: String
        var status: String
        var reason: String?
        let intent: String
        let input: JSONObject
        var requestId: String?
        var planHash: String?
        var expectedPlanHash: String?
        var binding: JSONObject?
        var generation: Int?
        var receivers: [String]?
        var preview: [JSONObject]?
        /// The control each step found. A name can hold what the person typed, so only a preview's own reply says it, never an event or the log.
        var found: [JSONObject] = []
        var verdict: String?
        var askAll = false
        var steps: [JSONObject]
        var context: String?
        var userNote: String?
        var returned: Bool?
        var returnReason: String?
        var decisionId: String?
        var handoffDeadline: Int?
        /// While the pill asks: which step, what it would do and why it asks first.
        var asking: JSONObject?
        var executor: String?
        let createdAt: String
        var updatedAt: String
        var stopping: String?
        /// With driver-only: whose plan it is, and what stops it once they go quiet.
        var caller: Caller?
        var quiet: DispatchWorkItem?
        var callerGone = false
        /// It ended without the Mac's word, so its caller must look, whatever its steps say.
        var unsure = false
        var waiters = [UUID: () -> Void]()

        init(input: JSONObject) {
            planId = HandsHub.newId("p")
            status = "running"
            intent = input.string("intent")
            self.input = input
            let count = (input["steps"] as? [Any])?.count ?? 0
            steps = (0..<count).map { ["i": $0 + 1, "status": "not_run"] }
            createdAt = HandsClock.now()
            updatedAt = createdAt
        }

        var inputSteps: [JSONObject] { input["steps"] as? [JSONObject] ?? [] }
    }

    private static var wallMs: Int { Int(Date().timeIntervalSince1970 * 1000) }

    final class DecisionRecord {
        var deadline = 0
        let id: String
        let planId: String
        let planHash: String
        let step: Int?
        var done = false
        var timer: DispatchWorkItem?
        var resolve: ((String, String) -> Void)?
        init(id: String, planId: String, planHash: String, step: Int?) {
            self.id = id
            self.planId = planId
            self.planHash = planHash
            self.step = step
        }
    }

    private static let terminal: Set<String> = ["done", "unconfirmed", "stopped", "stopped_by_user", "denied", "error", "previewed"]

    static func newId(_ prefix: String) -> String { "\(prefix)_\((try? randomHex(6)) ?? UUID().uuidString.prefix(12).lowercased())" }

    private func after(_ ms: Int, _ work: @escaping () -> Void) -> DispatchWorkItem {
        let item = DispatchWorkItem(block: work)
        queue.asyncAfter(deadline: .now() + .milliseconds(ms), execute: item)
        return item
    }

    // MARK: Events and log

    private func emit(_ kind: String, _ data: JSONObject) {
        seq += 1
        let event = Event(seq: seq, kind: kind, time: HandsClock.now(), data: HandsRules.redact(data) as? JSONObject ?? [:])
        ring.append(event)
        if ring.count > HandsRules.limit("eventBuffer") { ring.removeFirst() }
        let payload = frame(event)
        for (id, sub) in subscribers where !sub.stream.send(event: event.kind, data: payload, id: String(event.seq)) {
            subscribers[id] = nil
        }
        var line = event.data
        line["seq"] = event.seq
        line["kind"] = event.kind
        line["time"] = event.time
        policy.log(line)
        if Date().timeIntervalSince(lastPrune) > 6 * 3600 {
            lastPrune = Date()
            policy.pruneLog()
        }
        mirrorDiagnosticEvent(kind: kind, data: data)
        onChange?()
    }

    private func mirrorDiagnosticEvent(kind: String, data: JSONObject) {
        switch kind {
        case "executor.connected", "executor.disconnected":
            var fields: [String: DiagnosticValue] = [:]
            if let surface = data["surface"] as? String { fields["surface"] = .string(surface) }
            DiagnosticLog.info("hands", kind, fields)
        case "session.state":
            var fields: [String: DiagnosticValue] = [:]
            if let state = data["state"] as? String { fields["state"] = .string(state) }
            if let by = data["by"] as? String { fields["by"] = .string(by) }
            if let handback = data["handback"] as? String { fields["handback"] = .string(handback) }
            if let surface = data["surface"] as? String { fields["surface"] = .string(surface) }
            DiagnosticLog.info("hands", "session.state", fields)
        case "plan.received":
            var fields: [String: DiagnosticValue] = [:]
            if let planId = data["plan_id"] as? String { fields["planId"] = .string(planId) }
            if let verdict = data["verdict"] as? String { fields["verdict"] = .string(verdict) }
            if let steps = data["steps"] as? [Any] { fields["stepCount"] = .int(steps.count) }
            DiagnosticLog.info("hands", "plan.received", fields)
        case "plan.paused", "plan.resumed", "human.took_over":
            var fields: [String: DiagnosticValue] = [:]
            if let planId = data["plan_id"] as? String { fields["planId"] = .string(planId) }
            if let by = data["by"] as? String { fields["by"] = .string(by) }
            if let reason = data["reason"] as? String { fields["reason"] = .string(reason) }
            if let surface = data["surface"] as? String { fields["surface"] = .string(surface) }
            DiagnosticLog.info("hands", kind, fields)
        case "plan.finished":
            var fields: [String: DiagnosticValue] = [:]
            let status = data["status"] as? String
            if let planId = data["plan_id"] as? String { fields["planId"] = .string(planId) }
            if let status { fields["status"] = .string(status) }
            if let reason = data["reason"] as? String { fields["reason"] = .string(reason) }
            if let steps = data["steps"] as? [Any] { fields["stepCount"] = .int(steps.count) }
            let level: DiagnosticLog.Level = status == "error" ? .error : (status == "denied" || status == "unconfirmed") ? .warn : .info
            DiagnosticLog.record(level, "hands", "plan.finished", fields)
        default:
            break
        }
    }

    private func frame(_ event: Event) -> String {
        var data = event.data
        data["seq"] = event.seq
        data["time"] = event.time
        let bytes = (try? JSONSerialization.data(withJSONObject: data, options: .withoutEscapingSlashes)) ?? Data("{}".utf8)
        return String(decoding: bytes, as: UTF8.self)
    }

    func subscribe(_ stream: HubEventStream, principal: HubPrincipal, valid: @escaping () -> Bool, lastEventId: String?) throws {
        guard subscribers.count < maxSubscribers else { throw HandsError(503, "too_many_subscribers") }
        let sub = Subscriber(stream: stream, decider: principal.scopes.contains(.handsDecide), valid: valid)
        let id = ObjectIdentifier(stream)
        stream.comment("connected seq=\(seq)")
        if let lastEventId, lastEventId.range(of: #"^\d{1,15}$"#, options: .regularExpression) != nil,
           let last = Int(lastEventId), last < seq {
            let oldest = ring.first?.seq ?? seq + 1
            if last < oldest - 1 {
                let gap = Event(seq: seq, kind: "expired", time: HandsClock.now(), data: ["oldest_seq": oldest, "last_event_id": last])
                stream.send(event: gap.kind, data: frame(gap), id: String(gap.seq))
            } else {
                for event in ring where event.seq > last { stream.send(event: event.kind, data: frame(event), id: String(event.seq)) }
            }
        }
        subscribers[id] = sub
        stream.onEnd = { [weak self] _ in self?.async { self?.subscribers[id] = nil } }
    }

    /// Live deciders. A stream whose token has expired or been revoked is dropped here.
    private func deciders() -> Int {
        var count = 0
        for (id, sub) in subscribers where sub.decider {
            guard sub.stream.isOpen else { subscribers[id] = nil; continue }
            if sub.valid() { count += 1 } else { sub.stream.close(); subscribers[id] = nil }
        }
        return count
    }

    /// Ends streams whose token has gone. The stream's own keepalive notices a vanished reader.
    private func revalidate() {
        for (id, sub) in subscribers where !sub.valid() {
            sub.stream.close()
            subscribers[id] = nil
        }
    }

    // MARK: Executors

    private func sweepExecutors() {
        revalidate()
        let enabled = followSwitch()
        if let active, !enabled { _ = try? stop(active.planId, ["action": "stop"]) }
        settle()
        let now = Date()
        for ex in executors.values {
            if ex.local != nil || ex.parked != nil || now.timeIntervalSince(ex.lastSeen) * 1000 < Double(Self.executorStaleMs) { continue }
            if ex.connected { disconnect(ex) }
            for (id, item) in pending where item.executor == ex.key {
                item.timer?.cancel()
                pending[id] = nil
                item.done(.failure(HandsError(502, "executor_lost")))
            }
        }
    }

    private var revisionScope = UUID().uuidString

    private func disconnect(_ ex: Executor) {
        revisionScope = UUID().uuidString
        ex.connected = false
        ex.queue = ex.queue.filter { ["stop", "decide"].contains($0.string("kind")) }
        emit("executor.disconnected", ["executor": ex.id, "surface": ex.surface, "label": ex.label])
    }

    private var driverOnly: Bool { policy.policy.string("clients") == "driver-only" }

    /// Mac windows (and "mac", this Mac with no window yet) go to the Mac executor, tabs to the browser one.
    /// With no target, the surface asked for, else the browser executor if one is connected (as on the Node
    /// hub), else this Mac.
    func surface(for target: String?, wanted: String? = nil) -> String {
        if let target {
            if target == "mac" || target.hasPrefix("window:") { return "mac" }
            if target.hasPrefix("tab:") { return "browser" }
        }
        if let wanted { return wanted }
        if driverOnly { return "mac" }
        let connected = executors.values.filter(\.connected)
        if connected.contains(where: { $0.surface == "browser" }) { return "browser" }
        if connected.contains(where: { $0.surface == "mac" }) { return "mac" }
        return "browser"
    }

    private func pickExecutor(_ target: String?, surface wanted: String? = nil) throws -> Executor {
        let surface = surface(for: target, wanted: wanted)
        // Every surface must stop for the person, and Chrome cannot see them use the Mac.
        if surface == "browser", driverOnly {
            throw HandsError(403, "browser_unavailable", "Hands cannot use Chrome tabs in this setup yet. Do not try again: use another tool for web pages.")
        }
        var best: Executor?
        for ex in executors.values where ex.connected && ex.surface == surface {
            if let target, target != "mac" {
                let hasTarget = ex.local?.ownsTarget(target) ?? ex.liveTargets.contains(where: { $0.string("id") == target })
                if !hasTarget { continue }
            }
            if best == nil || ex.lastSeen > best!.lastSeen { best = ex }
        }
        if best == nil, let target, executors.values.contains(where: { $0.connected && $0.surface == surface }) {
            throw HandsError(404, "unknown_target", "No connected executor offers \(target). Check hands_status for targets.")
        }
        guard let best else {
            throw HandsError(503, "no_executor", surface == "mac"
                ? "No mac executor is connected. Turn on Hands in Foveo for Mac (Hands in the sidebar) and grant Accessibility."
                : "No browser executor is connected. Turn Hands on in Foveo for Chrome.")
        }
        return best
    }

    /// Drops the executors of tokens just replaced: a parked poll ends now, and pending commands fail.
    func forget(executorsOf tokenIds: [String]) {
        guard !tokenIds.isEmpty else { return }
        sync {
            for (key, ex) in executors where tokenIds.contains(where: { key.hasPrefix("\($0):") }) {
                ex.takeParked()?(nil)
                for (id, item) in pending where item.executor == key {
                    item.timer?.cancel()
                    pending[id] = nil
                    item.done(.failure(HandsError(502, "executor_lost")))
                }
                if ex.connected { disconnect(ex) }
                executors[key] = nil
                executorOrder.removeAll { $0 == key }
            }
        }
    }

    /// Connected executors on one surface, for Settings.
    func connectedExecutors(surface: String) -> Int {
        sync { executors.values.filter { $0.connected && $0.surface == surface }.count }
    }

    /// The in-process Mac executor. Registered while Hands may drive this Mac, removed otherwise.
    func attach(_ local: HandsLocalExecutor?) {
        sync {
            let key = "local:mac"
            if let local {
                let ex = executors[key] ?? Executor(key: key, id: Self.newId("x"), label: local.label, surface: "mac")
                ex.local = local
                ex.lastSeen = Date()
                if executors[key] == nil { executors[key] = ex; executorOrder.append(key) }
                if !ex.connected {
                    ex.connected = true
                    // Nobody can say what the person did while the Mac was away.
                    lastTakeoverAt = HandsClock.now()
                    emit("executor.connected", ["executor": ex.id, "surface": "mac", "label": ex.label])
                }
            } else if let ex = executors[key] {
                for (id, item) in pending where item.executor == key {
                    item.timer?.cancel()
                    pending[id] = nil
                    item.done(.failure(HandsError(502, "executor_lost")))
                }
                if ex.connected { disconnect(ex) }
                executors[key] = nil
                executorOrder.removeAll { $0 == key }
            }
        }
    }

    /// While Hands is off an executor may only collect the stop or decision for the plan it was running.
    func teardown(_ principal: HubPrincipal) -> JSONObject? {
        for ex in executors.values where ex.key.hasPrefix("\(principal.id):") {
            if let index = ex.queue.firstIndex(where: { ["stop", "decide"].contains($0.string("kind")) }) {
                ex.lastSeen = Date()
                return ex.queue.remove(at: index)
            }
        }
        return nil
    }

    private func deliver(_ ex: Executor, _ command: JSONObject, front: Bool = false) {
        if let local = ex.local {
            local.receive(command)
            return
        }
        if let parked = ex.takeParked() {
            parked(command)
            return
        }
        if front { ex.queue.insert(command, at: 0) } else { ex.queue.append(command) }
    }

    private func send(_ ex: Executor, _ command: JSONObject, timeoutMs: Int, _ done: @escaping (Result<JSONObject, HandsError>) -> Void) {
        let id = command.string("id")
        var item = Pending(command: command, executor: ex.key, done: done)
        item.timer = after(timeoutMs) { [weak self] in
            guard let self, let item = self.pending.removeValue(forKey: id) else { return }
            ex.queue.removeAll { $0.string("id") == id }
            item.done(.failure(HandsError(504, "executor_timeout")))
        }
        pending[id] = item
        deliver(ex, command)
    }

    /// One long poll. `answer` gets a command, or nil when the park ended with nothing to do.
    func poll(_ principal: HubPrincipal, surface: String, label: String, answer: @escaping (JSONObject?) -> Void) throws -> (Executor, UUID?) {
        // Only a token made for the Mac connects as the Mac: nothing else can say what it does, or that the person gave it back.
        guard principal.surface == surface || (principal.surface == nil && surface != "mac") else {
            let fix = surface == "mac" ? "Update Foveo on this Mac, or create" : "Create"
            throw HandsError(403, "wrong_surface", "This token was not made for \(surface). \(fix) one with \"surface\": \"\(surface)\".")
        }
        let key = "\(principal.id):\(surface)"
        var ex = executors[key]
        if ex == nil {
            if executors.count >= maxExecutors {
                for (k, e) in executors where !e.connected && e.local == nil { executors[k] = nil; executorOrder.removeAll { $0 == k } }
                if executors.count >= maxExecutors { throw HandsError(503, "too_many_executors") }
            }
            let made = Executor(key: key, id: Self.newId("x"), label: label, surface: surface)
            executors[key] = made
            executorOrder.append(key)
            ex = made
        }
        let executor = ex!
        executor.lastSeen = Date()
        executor.label = label
        if !executor.connected {
            executor.connected = true
            if surface == "mac" { lastTakeoverAt = HandsClock.now() }
            emit("executor.connected", ["executor": executor.id, "surface": surface, "label": label])
        }
        // A newer poll replaces an older parked one.
        executor.takeParked()?(nil)
        if !executor.queue.isEmpty {
            answer(executor.queue.removeFirst())
            return (executor, nil)
        }
        var finished = false
        let finish: (JSONObject?) -> Void = { command in
            guard !finished else { return }
            finished = true
            executor.lastSeen = Date()
            answer(command)
        }
        let token = UUID()
        executor.parked = finish
        executor.parkedToken = token
        return (executor, token)
    }

    /// The parked poll's connection ended without an answer (timeout or a vanished client).
    func pollEnded(_ executor: Executor, token: UUID, disconnected: Bool) {
        guard executor.parkedToken == token, let parked = executor.takeParked() else { return }
        executor.lastSeen = Date()
        if disconnected, executor.connected { disconnect(executor) }
        parked(nil)
    }

    func result(_ principal: HubPrincipal, _ body: Any) throws {
        let input: JSONObject
        do { input = try HandsValidator.object("ExecutorResult", body) } catch { throw HandsError.invalid(error) }
        try result(executorPrefix: "\(principal.id):", input)
    }

    private func result(executorPrefix: String, _ input: JSONObject) throws {
        let id = input.string("command_id")
        guard let item = pending[id], item.executor.hasPrefix(executorPrefix) else { throw HandsError(404, "unknown_command") }
        item.timer?.cancel()
        pending[id] = nil
        guard input["ok"] as? Bool == true else {
            let error = input["error"] as? String ?? "executor_error"
            item.done(.failure(HandsError(502, "executor_error", error, extra: ["executor_error": error])))
            return
        }
        let kind = item.command.string("kind")
        let def = kind == "look" ? "LookResult" : kind == "preview" ? "PreviewResult" : kind == "session" ? "SessionResult" : "RunResult"
        do {
            item.done(.success(try HandsValidator.object(def, input["result"] ?? JSONObject())))
        } catch {
            item.done(.failure(HandsError(502, "executor_bad_result")))
            throw HandsError(400, "invalid_result", (error as? HandsValidator.Failure)?.issues.prefix(3).joined(separator: "; "))
        }
    }

    func event(_ principal: HubPrincipal, _ body: Any) throws {
        let input: JSONObject
        do { input = try HandsValidator.object("ExecutorEvent", body) } catch { throw HandsError.invalid(error) }
        guard let ex = executors.values.first(where: { $0.key.hasPrefix("\(principal.id):") && $0.connected }) else {
            throw HandsError(409, "not_polling", "Poll before posting events.")
        }
        try event(from: ex, input)
    }

    private func event(from ex: Executor, _ input: JSONObject) throws {
        let kind = input.string("kind")
        if kind == "targets" {
            ex.targets = input["targets"] as? [JSONObject] ?? []
            return
        }
        if input["person_busy"] as? Bool == true { ex.busyUntil = Date().addingTimeInterval(2) }
        if kind == "session.state" {
            // The session and its hold are the Mac's: another executor cannot give the Mac back.
            guard ex.surface == "mac" else { throw HandsError(403, "not_the_mac", "Only the Mac reports its session.") }
            if input.string("handback") == "taken_over" { lastTakeoverAt = HandsClock.now() }
            if let state = input["state"] as? String {
                let ends = state == "ended" || state == "off"
                if ends { lastHold = nil }
                else if let hold = (input["hold"] as? JSONObject)?.string("id"), hold != lastHold?.id { lastHold = (hold, callerNow?.id) }
                doubt?.ends = ends
                if ends {
                    lastProof = nil
                    if doubt == nil { owner = nil }
                    revisionScope = UUID().uuidString
                }
                var now: JSONObject = ["state": state]
                if let handback = input["handback"] as? String { now["handback"] = handback }
                if let hold = input["hold"] as? JSONObject { now["hold"] = hold }
                if let started = input["started_at"] { now["started_at"] = started }
                if let windows = input["agent_windows"] { now["agent_windows"] = windows }
                if let opened = input["opened_windows"] as? [JSONObject], !opened.isEmpty { now["opened_windows"] = opened }
                if let secure = input["secure_input"] as? JSONObject { now["secure_input"] = secure }
                session = now
            }
            // The person's End in the bar: whatever runs stops there, and new work waits for them.
            if input.string("state") == "ended", input.string("by") == "person" { humanEnded() }
            // Their takeover ends the Mac's own running plan there. One waiting for a decision, or in the browser, stops here.
            if input.string("handback") == "taken_over", let active, active.executor != ex.key || active.status == "waiting" {
                _ = try? stop(active.planId, ["action": "stop"])
            }
            var fields: JSONObject = ["surface": ex.surface]
            for key in ["state", "by", "handback", "hold", "agent_windows", "opened_windows", "secure_input"] where input[key] != nil {
                fields[key] = input[key]
            }
            emit(kind, fields)
            return
        }
        if kind == "desktop.parked" {
            var fields: JSONObject = ["surface": ex.surface]
            for key in ["window", "how"] where input[key] != nil { fields[key] = input[key] }
            emit(kind, fields)
            return
        }
        let plan = (input["plan_id"] as? String).flatMap { plans[$0] }
        guard let plan, plan === active, plan.executor == ex.key else {
            throw HandsError(409, "not_running", "That plan is not running on this executor.")
        }
        if kind == "decision.request" {
            guard let step = input["step"] as? Int else { throw HandsError(400, "invalid_request", "step is required") }
            plan.asking = Self.asking(input)
            decideLateStep(plan, step: step, ex: ex, questionId: input["question_id"] as? String, deadline: input["decision_deadline_ms"] as? Int)
            return
        }
        if kind == "step.answered" {
            guard let step = input["step"] as? Int, let outcome = input["outcome"] as? String else { throw HandsError(400, "invalid_request") }
            var answered: JSONObject = ["plan_id": plan.planId, "step": step, "source": "\(ex.surface)_pill", "outcome": outcome]
            if let note = HandsRules.sanitizeUserNote(input["user_note"] as? String) {
                plan.userNote = note
                answered["user_note"] = note
            }
            emit("decision.made", answered)
            return
        }
        let eventNote = HandsRules.sanitizeUserNote(input["user_note"] as? String)
        if let eventNote { plan.userNote = eventNote }
        // Only the person's Resume ends a pause. A step.started sent before the pause landed must not.
        if kind == "plan.resumed", ["paused", "paused_by_user"].contains(plan.status), plan.stopping != "stop" {
            plan.stopping = nil
            setStatus(plan, "running")
        }
        if kind == "step.asking" { plan.asking = Self.asking(input) }
        if kind == "step.asking", plan.status == "running", plan.stopping == nil { setStatus(plan, "waiting", "asking_in_pill") }
        if kind == "step.started", plan.status == "waiting", plan.stopping == nil { setStatus(plan, "running") }
        if kind == "step.started", let step = input["step"] as? Int, step >= 1, step <= plan.steps.count {
            plan.steps[step - 1] = ["i": step, "status": "unknown"]
        }
        if kind == "step.finished", let step = input["step"] as? Int, step >= 1, step <= plan.steps.count, let status = input["status"] {
            // The Mac lists its windows only between commands, so one a step just opened counts from here.
            if let opened = input["target"] as? String, opened.hasPrefix("window:"), !ex.targets.contains(where: { $0.string("id") == opened }) {
                ex.targets.append(["id": opened, "surface": "mac"])
            }
            var entry: JSONObject = ["i": step, "status": status]
            if let effect = input["effect"] { entry["effect"] = effect }
            if let ms = input["ms"] { entry["ms"] = ms }
            if let target = input["target"] { entry["target"] = target }
            if let route = input["route"] { entry["route"] = route }
            if let evidence = input["evidence"] { entry["evidence"] = evidence }
            if let verification = input["verification"] { entry["verification"] = verification }
            if let hit = input["hit"] { entry["hit"] = hit }
            if let refNow = input["ref_now"] { entry["ref_now"] = refNow }
            if input["closed"] as? Bool == true { entry["closed"] = true }
            if (input.string("status") == "failed" || (input.string("status") == "not_run" && input.string("reason") == "skipped_by_user")),
               let reason = input["reason"] { entry["reason"] = reason }
            if let eventNote { entry["user_note"] = eventNote }
            plan.steps[step - 1] = entry
        }
        if kind == "plan.paused" || kind == "human.took_over" { setStatus(plan, "paused_by_user", input["reason"] as? String) }
        var fields = input
        fields["kind"] = nil
        fields["targets"] = nil
        fields["surface"] = ex.surface
        if let origin = plan.binding?["origin"] { fields["origin"] = origin }
        // Events this hub's schema does not list (an executor newer than the hub) still change state above.
        if HandsValidator.events.contains(kind) { emit(kind, fields) }
    }

    /// The step a question in the pill is about, as hands_run and hands_status show it.
    static func asking(_ event: JSONObject) -> JSONObject {
        var out = JSONObject()
        for key in ["step", "do", "what", "why", "unverified_before"] where event[key] != nil { out[key] = event[key] }
        return out
    }

    // MARK: Session

    /// The person ended the session (the bar's End, or Hands turned off): stop, and hold new work for a while.
    func humanEnded(now: Date = Date()) {
        (lastProof, lastHold) = (nil, nil)
        cooldownUntil = now.addingTimeInterval(Self.sessionCooldown)
        if let active { _ = try? stop(active.planId, ["action": "stop"]) }
    }

    /// Follows the Hands switch. Turning Hands off is the person ending the session; turning it back on is
    /// their own yes, so their End no longer holds. Read on every sweep and every cooldown check.
    @discardableResult
    private func followSwitch() -> Bool {
        let enabled = policy.enabled
        if lastEnabled == true, !enabled { switchedOff() }
        if lastEnabled == false, enabled { cooldownUntil = .distantPast }
        lastEnabled = enabled
        return enabled
    }

    /// Hands was turned off (here, or by Foveo for Chrome's leave): the person ended the session.
    func switchedOff() {
        lastEnabled = false
        // The Mac may be gone before it can say its session ended.
        session = nil
        (owner, doubt) = (nil, nil)
        humanEnded()
    }

    /// Milliseconds the person's End still holds, or 0.
    func cooldownLeftMs(now: Date = Date()) -> Int {
        followSwitch()
        return max(0, Int((cooldownUntil.timeIntervalSince(now) * 1000).rounded(.up)))
    }

    /// Refuses new work while the person has the Mac, or their End holds.
    private func admitWork() throws {
        if endingSession { throw HandsError(409, "busy", "Wait for session cleanup to finish.") }
        let left = cooldownLeftMs()
        if session?.string("handback") == "taken_over" { throw HandsError(409, "paused_by_user", "Wait for the person to Resume or End.") }
        guard left == 0 else {
            throw HandsError(409, "session_ended", Self.sessionEndedContext, extra: Self.sessionEndedBody(remainingMs: left))
        }
    }

    /// With driver-only the Mac is one caller's at a time. Others are refused, and told whose it is, before
    /// they change anything, the name in the bar included.
    @discardableResult
    private func admitCaller(_ caller: Caller?, agent: String?) throws -> Caller? {
        guard driverOnly else {
            if let agent { self.agent = agent }
            return nil
        }
        guard let caller, caller.name?.isEmpty == false else { throw HandsError(400, "caller_required", "Say whose call this is: add ?caller=<id>&caller_name=<name>.") }
        if let owner = callerNow, owner.id != caller.id {
            throw HandsError(409, "busy", "Another caller has the Mac. Try again once it is done.", extra: ["held_by": owner.json])
        }
        self.agent = caller.name
        return caller
    }

    private var callerNow: Caller? { active?.caller ?? owner }

    /// The plan's caller asked about it. Until it starts, only the request that brought it says they are there.
    private func hear(_ plan: Plan, _ caller: Caller?) {
        if plan.quiet != nil, caller?.id == plan.caller?.id { mind(plan) }
    }

    /// Once its caller goes quiet nobody is minding the plan, so it stops.
    private func mind(_ plan: Plan) {
        guard plan.caller != nil, !Self.terminal.contains(plan.status) else { return }
        plan.quiet?.cancel()
        plan.quiet = after(callerQuietMs) { [weak self, weak plan] in
            guard let self, let plan, self.active === plan else { return }
            plan.callerGone = plan.stopping != "stop"
            _ = try? self.stop(plan.planId, ["action": "stop"])
        }
    }

    /// The Mac's word on a run: from here it is `next`'s, or nobody's once its session is over.
    private func settled(_ plan: Plan, _ next: Caller? = nil) {
        guard let doubt, doubt.plan === plan else { return }
        owner = doubt.ends ? nil : next
        if owner == nil { lastHold = nil }
        self.doubt = nil
    }

    /// Asks the Mac about a run that ended without its word. It answers once that run is over.
    private func settle() {
        guard let plan = doubt?.plan, plan !== active, !settling else { return }
        // The one that was given it. After a restart Foveo for Mac connects as a new one, with nothing left to run.
        let own = executors[plan.executor ?? ""].flatMap { $0.connected ? $0 : nil }
        guard let ex = own ?? macExecutors.first else { return }
        settling = true
        send(ex, ["id": Self.newId("c"), "kind": "session", "op": "settle"], timeoutMs: commandTimeoutMs) { [weak self] result in
            guard let self else { return }
            self.settling = false
            if case .success = result { self.settled(plan) }
        }
    }

    private var macExecutors: [Executor] {
        executorOrder.compactMap { executors[$0] }.filter { $0.connected && $0.surface == "mac" }
    }

    private func withAgent(_ command: JSONObject, _ ex: Executor) -> JSONObject {
        guard ex.surface == "mac", let agent else { return command }
        var out = command
        out["agent"] = String(agent.prefix(100))
        return out
    }

    /// True when the Mac session bar is paused for a genuine human pause or secure-field handback
    /// (NOT merely a `secure_input` handback, which lets `HandsMacExecutor` adjudicate escape via
    /// `open <otherApp>` and never blocks `hands_end_session`).
    private var isSessionPausedByUser: Bool {
        session?.string("state") == "paused" && session?.string("handback") != "secure_input"
    }

    /// Reconciles local Mac executors when Secure Event Input has cleared (e.g. Safari closed or left)
    /// so `hands_status` immediately clears the `.secureInput` handback banner and unblocks the session.
    private func reconcileLocalSecureInputHandback() {
        for ex in macExecutors {
            guard let mac = ex.local as? HandsMacExecutor else { continue }
            let cleared = mac.clearSecureInputHandbackIfInactive()
            if (cleared || !mac.isSecureInputActive),
               session?.string("state") == "paused",
               session?.string("handback") == "secure_input" {
                session?["state"] = "thinking"
                session?.removeValue(forKey: "handback")
                session?.removeValue(forKey: "secure_input")
            }
        }
    }

    /// Wakes the session bar (hands_status). Fire and forget: nobody waits on the bar.
    private func touchSession() {
        // The person's End holds: nothing wakes the bar until it lifts.
        guard policy.enabled, !endingSession, cooldownLeftMs() == 0 else { return }
        for ex in macExecutors {
            send(ex, withAgent(["id": Self.newId("c"), "kind": "session", "op": "touch"], ex), timeoutMs: sessionTouchMs) { [weak self] result in
                if case .success(let now) = result {
                    if now["person_busy"] as? Bool == true { ex.busyUntil = Date().addingTimeInterval(2) }
                    if let state = now["state"] as? String {
                        var updated: JSONObject = ["state": state]
                        if let handback = now["handback"] as? String { updated["handback"] = handback }
                        if let hold = now["hold"] as? JSONObject { updated["hold"] = hold }
                        if let started = now["started_at"] {
                            updated["started_at"] = started
                        } else if !["off", "ended"].contains(state),
                                  self?.session?.string("state") == state,
                                  let existingStarted = self?.session?["started_at"] {
                            updated["started_at"] = existingStarted
                        }
                        if let windows = now["agent_windows"] { updated["agent_windows"] = windows }
                        if let opened = now["opened_windows"] as? [JSONObject], !opened.isEmpty { updated["opened_windows"] = opened }
                        if let secure = now["secure_input"] as? JSONObject { updated["secure_input"] = secure }
                        self?.session = updated
                    }
                }
            }
        }
    }

    /// Cleanup is not Stop. A human takeover can still be on its way from the executor.
    func endSession(_ body: Any?, agent: String? = nil, caller: Caller? = nil, _ done: @escaping (Result<JSONObject, HandsError>) -> Void) {
        let input: JSONObject
        do { input = try HandsValidator.object("EndSessionInput", body ?? JSONObject()) } catch { return done(.failure(HandsError.invalid(error))) }
        reconcileLocalSecureInputHandback()
        let paused = HandsError(409, "paused_by_user", "Wait for the person to Resume or End. Do not stop or restart their work.")
        if active?.status == "paused_by_user" || isSessionPausedByUser { return done(.failure(paused)) }
        do { try admitCaller(caller, agent: agent) } catch { return done(.failure(error as! HandsError)) }
        guard active == nil, !endingSession else {
            return done(.failure(HandsError(409, "busy", "A plan is still active. Wait for it to finish.")))
        }
        guard doubt == nil || !macExecutors.isEmpty else {
            return done(.failure(HandsError(503, "no_executor", "The Mac has not said its last run stopped. Try again once it is connected.")))
        }
        revisionScope = UUID().uuidString
        endingSession = true
        var pending = macExecutors
        var reply: JSONObject = ["state": "ended"]
        func next() {
            guard !pending.isEmpty else {
                endingSession = false
                lastProof = nil
                session = ["state": "off"]
                (owner, doubt, lastHold) = (nil, nil, nil)
                emit("session.state", ["state": "ended", "by": "agent"])
                return done(.success(["ok": true, "session": reply]))
            }
            let ex = pending.removeFirst()
            var command: JSONObject = ["id": Self.newId("c"), "kind": "session", "op": "end"]
            if let tidy = input["tidy"] { command["tidy"] = tidy }
            send(ex, withAgent(command, ex), timeoutMs: commandTimeoutMs) { result in
                switch result {
                case .failure(let error):
                    self.endingSession = false
                    done(.failure(error))
                case .success(let answer):
                    guard answer.string("state") == "ended" else {
                        self.endingSession = false
                        return done(.failure(paused))
                    }
                    reply = answer
                    next()
                }
            }
        }
        next()
    }

    private static let resumeRefused = [
        "not_held": "That hold is over, or a newer one replaced it. Read session.hold again.",
        "screen_locked": "The Mac is locked. Unlock it first.",
        "busy": "The last plan is still stopping. Try again in a moment.",
        "takeover_unavailable": "Foveo cannot see the person use the Mac. Check its Accessibility permission.",
    ]

    /// A password is the person's to type, so a run that met one leaves them the Mac. A preview alone never does.
    private func handOver(_ plan: Plan) {
        guard let ex = plan.executor.flatMap({ executors[$0] }), ex.surface == "mac", driverOnly else { return }
        send(ex, ["id": Self.newId("c"), "kind": "session", "op": "hand_over"], timeoutMs: sessionTouchMs) { _ in }
    }

    /// Gives the Mac back to the agent, for the hold the person saw. It says why when it cannot.
    func resumeSession(_ body: Any, _ done: @escaping (Result<JSONObject, HandsError>) -> Void) {
        let input: JSONObject
        do { input = try HandsValidator.object("ResumeInput", body) } catch { return done(.failure(HandsError.invalid(error))) }
        guard let ex = macExecutors.first else {
            return done(.failure(HandsError(503, "no_executor", "Foveo for Mac is not connected.")))
        }
        send(ex, ["id": Self.newId("c"), "kind": "session", "op": "resume", "hold": input.string("hold")], timeoutMs: commandTimeoutMs) { [weak self] result in
            switch result {
            case .failure(let error): done(.failure(error))
            case .success(let now):
                if let refused = now["refused"] as? String {
                    return done(.failure(HandsError(409, refused, Self.resumeRefused[refused])))
                }
                self?.session = ["state": now.string("state")]
                done(.success(["ok": true, "session": now]))
            }
        }
    }

    /// The bar's Pause or End, pressed by the person in an app of their own. What follows is the Mac's to report, as when they press it there.
    func pressBar(_ body: Any, _ done: @escaping (Result<JSONObject, HandsError>) -> Void) {
        let input: JSONObject
        do { input = try HandsValidator.object("PressInput", body) } catch { return done(.failure(HandsError.invalid(error))) }
        guard let ex = macExecutors.first else {
            return done(.failure(HandsError(503, "no_executor", "Foveo for Mac is not connected.")))
        }
        let button = input.string("button")
        send(ex, ["id": Self.newId("c"), "kind": "session", "op": "press_" + button], timeoutMs: commandTimeoutMs) { [weak self] result in
            done(result.flatMap { now -> Result<JSONObject, HandsError> in
                guard now["pressed"] as? Bool == true else {
                    return .failure(HandsError(409, "not_pressed", "Nothing on the Mac took that press. If a plan is running there, update Foveo on that Mac."))
                }
                // Before the answer, as the Mac's own word on it may come after. The switch first: turned on since it was last read, it would lift this hold.
                if button == "end" {
                    self?.followSwitch()
                    self?.humanEnded()
                }
                return .success(["ok": true, "session": now])
            })
        }
    }

    // MARK: Look

    func look(_ body: Any, agent: String? = nil, caller: Caller? = nil, _ done: @escaping (Result<JSONObject, HandsError>) -> Void) {
        let input: JSONObject
        do { input = try HandsValidator.object("LookInput", body) } catch { return done(.failure(HandsError.invalid(error))) }
        do {
            try admitWork()
            try admitCaller(caller, agent: agent)
        } catch { return done(.failure(error as! HandsError)) }
        let ex: Executor
        do { ex = try pickExecutor(input["target"] as? String) } catch { return done(.failure(error as! HandsError)) }
        if input["menu_path"] != nil, ex.surface != "mac" {
            return done(.failure(HandsError(400, "invalid_input", "Application menus require a Mac window.")))
        }
        send(ex, withAgent(["id": Self.newId("c"), "kind": "look", "revision_scope": revisionScope, "input": input], ex), timeoutMs: commandTimeoutMs) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error): done(.failure(error))
            case .success(var look):
                let binding = look["binding"] as? JSONObject ?? [:]
                let policy = self.policy.policy
                if HandsRules.originMatches(binding["origin"] as? String, policy["deny_origins"] as? [String] ?? []) {
                    return done(.failure(HandsError(403, "denied_origin", "This site is on the Hands deny list.")))
                }
                if [binding["app"], binding["bundle"]].contains(where: { HandsRules.appMatches($0 as? String, policy["deny_apps"] as? [String] ?? []) }) {
                    return done(.failure(HandsError(403, "denied_app", "This app is on the Hands deny list.")))
                }
                if look["view"] == nil, input["visual"] != nil || input["since_revision"] != nil {
                    look["view"] = "full"
                    var omissions = [String]()
                    if input["visual"] != nil { omissions.append("visual_unavailable") }
                    if input["since_revision"] != nil { omissions.append("base_unavailable") }
                    look["omissions"] = omissions
                }
                look["note"] = HandsRules.note
                done(.success(look))
            }
        }
    }

    // MARK: Status

    func status(_ principal: HubPrincipal, includeHidden: Bool = false, compact: Bool = false) -> JSONObject {
        // First, so a status read right after Hands is turned off never shows what it ended.
        followSwitch()
        reconcileLocalSecureInputHandback()
        let read = policy.read()
        let current = read.policy
        let list: [JSONObject] = executorOrder.compactMap { executors[$0] }.map {
            ["id": $0.id, "label": $0.label, "surface": $0.surface, "connected": $0.connected, "last_seen": HandsClock.now($0.lastSeen)]
        }
        let enabled = current["enabled"] as? Bool ?? false
        let browsers = list.filter { $0.string("surface") == "browser" && $0["connected"] as? Bool == true }.count
        let macs = macExecutors.count
        let inventory = executorOrder.compactMap { executors[$0] }.filter(\.connected).flatMap(\.liveTargets)
        let browserTabs = inventory.filter { $0.string("surface") == "browser" }
        let hiddenBrowserTabs = browserTabs.filter { ($0["active"] as? Bool) != true }.count
        var browserSurface: JSONObject = ["available": enabled && browsers > 0 && !driverOnly, "executors": browsers]
        if hiddenBrowserTabs > 0 { browserSurface["hidden_tabs"] = hiddenBrowserTabs }
        let windows = inventory.filter { $0.string("surface") == "mac" }
        let managed = windows.filter { ["launched", "opened"].contains($0.string("agent")) }
        var mac: JSONObject = ["available": enabled && macs > 0, "executors": macs]
        if macs > 0 {
            mac["desktop"] = [
                "visible": managed.filter { $0["on_screen"] as? Bool == true }.count,
                "borrowed": windows.filter { $0.string("agent") == "borrowed" }.count,
                "tucked": managed.filter { !$0.string("parked").isEmpty }.count,
                "other_space": managed.filter { $0.string("parked") == "space" }.count,
            ]
        }
        if macs == 0 { mac["reason"] = "Turn on Hands in Foveo for Mac (Hands in the sidebar) and grant Accessibility." }
        let plan = active ?? planOrder.reversed().compactMap { plans[$0] }.first { $0.status != "previewed" }
        var policySummary: JSONObject = [
            "approval": current["approval"] ?? "builtin",
            "trust_mode": current["trust_mode"] ?? "promptless",
            "decide_on": current["decide_on"] ?? "sensitive",
            "decision_timeout_ms": current["decision_timeout_ms"] ?? 120000,
            "desktop": current["desktop"] ?? NSNull(),
            "idle_end_minutes": current["idle_end_minutes"] ?? 10,
        ]
        if !compact {
            policySummary["clients"] = current["clients"] ?? "mcp"
            policySummary["allow_remote"] = current["allowRemote"] ?? false
            policySummary["extension_pinned"] = (current["pinnedExtensionId"] as? String) != nil
            policySummary["deny_origins"] = (current["deny_origins"] as? [Any])?.count ?? 0
            policySummary["ask_origins"] = (current["ask_origins"] as? [Any])?.count ?? 0
            policySummary["deny_apps"] = (current["deny_apps"] as? [Any])?.count ?? 0
            policySummary["ask_apps"] = (current["ask_apps"] as? [Any])?.count ?? 0
            policySummary["builtin_guards"] = HandsRules.builtinGuards
        }
        var out: JSONObject = [
            "ok": true,
            "protocol": HandsSchema.protocolVersion,
            "capabilities": HandsSchema.capabilities,
            "enabled": enabled,
            "surfaces": ["browser": browserSurface, "mac": mac] as JSONObject,
            "executors": list,
            "targets": inventory.filter {
                includeHidden || ($0.string("surface") == "mac" ? $0["on_screen"] as? Bool != false : ($0["active"] as? Bool) == true)
            },
            "person_busy": active?.status == "paused_by_user" || isSessionPausedByUser || macExecutors.contains { ($0.local as? HandsMacExecutor)?.personBusy ?? ($0.busyUntil > Date()) },
            "plan": plan.map { compact ? summary($0) : view($0) } ?? NSNull(),
            "session": sessionView(),
            "policy": policySummary,
            "deciders": deciders(),
            "scopes": principal.scopes.filter { $0 != .eyes }.map(\.rawValue).sorted(),
            "seq": seq,
        ]
        if let error = read.error { out["policy_error"] = error }
        return out
    }

    /// The session bar as hands_status reports it: off while no Mac executor is there.
    private func sessionView() -> JSONObject {
        var out = macExecutors.isEmpty ? ["state": "off"] : (session ?? ["state": "off"])
        if let mac = macExecutors.compactMap({ $0.local as? HandsMacExecutor }).first {
            let opened = mac.openedWindowsSummary()
            if !opened.isEmpty { out["opened_windows"] = opened }
            else { out.removeValue(forKey: "opened_windows") }
            if let secure = mac.secureInputStatusSummary() { out["secure_input"] = secure }
            else { out.removeValue(forKey: "secure_input") }
        }
        if let caller = callerNow {
            out["caller"] = caller.json
            if let lastHold, lastHold.by == caller.id { out["last_hold_id"] = lastHold.id }
        }
        out["last_takeover_at"] = lastTakeoverAt
        let left = cooldownLeftMs()
        if left > 0 {
            out["ended_by_person"] = true
            out["retry_after_ms"] = left
        }
        return out
    }

    /// What Settings and the HUD read: the active plan and whether each surface has an executor.
    func snapshot() -> (active: JSONObject?, browserExecutors: Int, macExecutors: Int) {
        sync {
            let connected = executors.values.filter(\.connected)
            return (active.map(view), connected.filter { $0.surface == "browser" }.count, connected.filter { $0.surface == "mac" }.count)
        }
    }

    // MARK: Plans

    private func summary(_ plan: Plan) -> JSONObject {
        var out: JSONObject = ["plan_id": plan.planId, "status": plan.status, "intent": plan.intent]
        if let reason = plan.reason { out["reason"] = reason }
        if let returned = plan.returned { out["returned"] = returned }
        if let reason = plan.returnReason { out["return_reason"] = reason }
        if let note = plan.userNote { out["user_note"] = note }
        if let id = plan.decisionId, plan.status == "waiting" { out["decision_id"] = id }
        if let asking = plan.asking, plan.status == "waiting" { out["asking"] = asking }
        return out
    }

    private func view(_ plan: Plan) -> JSONObject {
        var out = summary(plan)
        out["steps"] = plan.steps
        out["created_at"] = plan.createdAt
        out["updated_at"] = plan.updatedAt
        if let hash = plan.planHash { out["plan_hash"] = hash }
        if let binding = plan.binding { out["binding"] = binding }
        if let context = plan.context { out["context"] = context }
        if plan.context != nil || plan.userNote != nil { out["note"] = HandsRules.note }
        return out
    }

    private func setStatus(_ plan: Plan, _ status: String, _ reason: String? = nil) {
        if status != "waiting" { plan.asking = nil }
        plan.status = status
        plan.reason = reason
        plan.updatedAt = HandsClock.now()
        for wake in Array(plan.waiters.values) { wake() }
        onChange?()
    }

    private func remember(_ plan: Plan) {
        plans[plan.planId] = plan
        planOrder.append(plan.planId)
        while plans.count > maxPlans, let oldest = planOrder.first(where: { plans[$0] !== active }) {
            plans[oldest] = nil
            planOrder.removeAll { $0 == oldest }
        }
    }

    private func forget(_ plan: Plan) {
        plans[plan.planId] = nil
        planOrder.removeAll { $0 == plan.planId }
    }

    func getPlan(_ id: String, caller: Caller? = nil) throws -> JSONObject {
        guard let plan = plans[id] else { throw HandsError(404, "unknown_plan") }
        hear(plan, caller)
        return responseView(plan)
    }

    /// 3-tier outcome flags matching Node `planOutcomeFlags` byte-for-byte:
    /// - `done`: `ok: true, verified: true, dispatched: true, needs_check: false`
    /// - `unconfirmed`: `ok: true, verified: false, dispatched: true, needs_check: true`
    /// - `paused_by_user`/`paused`/`stopped`/`stopped_by_user`/`denied`/`error`: `ok: false, verified: false`
    static func outcomeFlags(status: String, steps: [JSONObject]) -> (ok: Bool, verified: Bool, dispatched: Bool, needsCheck: Bool) {
        let paused = status == "paused_by_user" || status == "paused"
        let ok = !paused && (!Self.terminal.contains(status) || ["done", "previewed", "unconfirmed"].contains(status))
        let verified = status == "done"
        let dispatched: Bool
        if status == "done" || status == "unconfirmed" {
            dispatched = true
        } else if status == "previewed" {
            dispatched = false
        } else {
            dispatched = steps.contains { $0.string("status") != "not_run" }
        }
        let needsCheck = status == "unconfirmed"
            || (["stopped", "stopped_by_user", "denied", "error", "paused", "paused_by_user"].contains(status)
                && steps.contains {
                    $0.string("status") == "unknown" || ["sent", "unverified"].contains($0.string("effect"))
                })
        return (ok, verified, dispatched, needsCheck)
    }

    private func responseView(_ plan: Plan) -> JSONObject {
        var body = view(plan)
        let flags = Self.outcomeFlags(status: plan.status, steps: plan.steps)
        body["ok"] = flags.ok
        body["verified"] = flags.verified
        body["dispatched"] = flags.dispatched
        body["needs_check"] = flags.needsCheck || plan.unsure
        if let proof = lastProof, proof.id == plan.planId {
            body.merge(proof.fields) { value, _ in value }
        }
        return body
    }

    /// Ask the executor to resolve and classify without side effects, then hash what it said.
    private func resolvePlan(_ plan: Plan, _ done: @escaping (HandsError?) -> Void) {
        let ex: Executor
        do { ex = try pickExecutor(plan.input["target"] as? String, surface: plan.input["surface"] as? String) } catch { return done(error as? HandsError) }
        plan.executor = ex.key
        let mode = HandsRules.trustMode(of: policy.policy)
        send(ex, withAgent(["id": Self.newId("c"), "kind": "preview", "routes": true, "plan": plan.input, "trust_mode": mode], ex), timeoutMs: commandTimeoutMs) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error): done(error)
            case .success(let preview):
                var byIndex = [Int: JSONObject]()
                for step in preview["steps"] as? [JSONObject] ?? [] { byIndex[step["i"] as? Int ?? 0] = step }
                plan.binding = preview["binding"] as? JSONObject
                plan.generation = preview["generation"] as? Int
                let strict = plan.input["background_only"] as? Bool == true
                let receivers = plan.inputSteps.indices.map { byIndex[$0 + 1]?.string("receiver_id") ?? "" }
                plan.receivers = preview["background_only"] as? Bool == true ? receivers : nil
                plan.preview = plan.inputSteps.enumerated().map { index, step in
                    let resolved = byIndex[index + 1]
                    var entry: JSONObject = ["i": index + 1, "do": step.string("do"),
                                             "resolved": resolved?["resolved"] ?? "late", "tier": resolved?["tier"] ?? "unknown"]
                    if let target = step["target"] { entry["target"] = target }
                    if let path = step["path"] { entry["path"] = path }
                    if let key = step["key"] as? String, !HandsKeys.split(key).mods.isDisjoint(with: ["Meta", "Control", "Alt"]) {
                        entry["key"] = key
                    }
                    if resolved?.string("tier") == "blocked", resolved?.string("reason") == "secure_field" { entry["reason"] = "secure_field" }
                    entry["route"] = resolved?["route"]
                    let verb = step.string("do")
                    let permitted: String?
                    if ["wait", "assert"].contains(verb) { permitted = "read" }
                    else if plan.binding?.string("surface") == "browser" {
                        permitted = ["fill", "type", "select", "press", "toggle"].contains(verb) ? "dom" : nil
                    } else if verb == "fill" { permitted = "ax_value" }
                    else { permitted = ["press", "toggle", "menu"].contains(verb) ? "ax_action" : nil }
                    if strict, plan.receivers == nil || permitted == nil || resolved?.string("route") != permitted || receivers[index].isEmpty {
                        entry["tier"] = "blocked"
                        entry["reason"] = "background_unavailable"
                    }
                    if let why = resolved?["app_approval"] { entry["app_approval"] = why }
                    if resolved?["missing"] as? Bool == true { entry["missing"] = true }
                    if resolved?["opens"] as? Bool == true { entry["opens"] = true }
                    return entry
                }
                plan.found = plan.inputSteps.indices.map { index in (byIndex[index + 1] ?? [:]).filter { ["role", "name"].contains($0.key) } }
                let fingerprints: [JSONObject] = plan.inputSteps.indices.map { index in
                    let resolved = byIndex[index + 1]
                    var fingerprint: JSONObject = ["i": index + 1, "resolved": resolved?["resolved"] ?? "late",
                            "fingerprint": resolved?["fingerprint"] ?? NSNull(), "ref": resolved?["ref"] ?? NSNull()]
                    fingerprint["route"] = resolved?["route"]
                    return fingerprint
                }
                var identity: JSONObject = [
                    "protocol": HandsSchema.protocolVersion,
                    "binding": plan.binding ?? NSNull(),
                    "generation": plan.generation ?? NSNull(),
                    "steps": plan.inputSteps,
                    "fingerprints": fingerprints,
                ]
                if strict {
                    identity["background_only"] = true
                    identity["receivers"] = receivers
                }
                plan.planHash = HandsCanonical.sha256(HandsCanonical.encode(identity))
                self.classify(plan, self.policy.policy)
                done(nil)
            }
        }
    }

    /// Tiers and verdict against the policy in force now. Run again right before dispatch.
    private func classify(_ plan: Plan, _ policy: JSONObject) {
        let steps = plan.inputSteps
        plan.preview = plan.preview?.enumerated().map { index, entry in
            var entry = entry
            let tier = entry.string("tier")
            let resolved = tier == "write" && entry.string("resolved") == "now" && plan.binding?["window"] != nil
            let rule = HandsRules.ruleTier(steps[index], policy: policy, surface: plan.binding?["surface"] as? String,
                                           menuBundle: resolved ? plan.binding?["bundle"] as? String : nil)
            entry["tier"] = HandsRules.combine(rule: rule, executor: tier, verb: steps[index].string("do"))
            return entry
        }
        let origin = plan.binding?["origin"] as? String
        let names = [plan.binding?["app"], plan.binding?["bundle"]].compactMap { $0 as? String }
        let denied = HandsRules.originMatches(origin, policy["deny_origins"] as? [String] ?? []) ||
            names.contains { HandsRules.appMatches($0, policy["deny_apps"] as? [String] ?? []) }
        // An app the plan opens counts as much as the one it starts in.
        plan.askAll = HandsRules.originMatches(origin, policy["ask_origins"] as? [String] ?? []) ||
            names.contains { HandsRules.appMatches($0, policy["ask_apps"] as? [String] ?? []) } ||
            steps.contains { $0.string("do") == "open" && HandsRules.appMatches($0["app"] as? String, policy["ask_apps"] as? [String] ?? []) }
        let promptless = policy.string("approval") == "builtin" && HandsRules.trustMode(of: policy) == "promptless"
        let sensitive = !promptless && (plan.preview?.contains { $0.string("tier") == "submit" } ?? false)
        let appAsk = !promptless && (plan.preview?.contains(where: { $0["app_approval"] != nil }) ?? false)
        let everyPlan = policy.string("approval") == "external" && policy.string("decide_on") == "every_plan"
        plan.verdict = denied || (plan.preview?.contains { $0.string("tier") == "blocked" } ?? false) ? "blocked"
            : everyPlan || plan.askAll || sensitive || appAsk ? "needs_decision" : "runnable"
        if plan.preview?.contains(where: { $0.string("reason") == "secure_field" }) == true { plan.reason = "secure_field" }
        if plan.preview?.contains(where: { $0.string("reason") == "background_unavailable" }) == true { plan.reason = "background_unavailable" }
        if denied { plan.reason = origin != nil && HandsRules.originMatches(origin, policy["deny_origins"] as? [String] ?? []) ? "denied_origin" : "denied_app" }
    }

    private func previewBody(_ plan: Plan) -> JSONObject {
        let shown = HandsRules.previewVerdict(plan.verdict, steps: plan.preview ?? [])
        // A ref alone says nothing to whoever judges the plan. A plan the policy blocks gets no more than its look would.
        let steps = (plan.preview ?? []).enumerated().map { index, step in
            plan.verdict == "blocked" || !plan.found.indices.contains(index) ? step : step.merging(plan.found[index]) { own, _ in own }
        }
        return ["plan_id": plan.planId, "plan_hash": plan.planHash ?? NSNull(), "expires_in_ms": HandsRules.limit("previewTtlMs"),
                "binding": plan.binding ?? NSNull(), "steps": steps, "verdict": shown.verdict ?? NSNull(), "missing_steps": shown.missing]
    }

    private func respond(_ plan: Plan) -> (Int, JSONObject) {
        if plan.status == "error", plan.reason == "plan_hash_mismatch" {
            var body = view(plan)
            body["ok"] = false
            body["verified"] = false
            body["dispatched"] = false
            body["needs_check"] = false
            body["error"] = "plan_hash_mismatch"
            body["expected_plan_hash"] = plan.expectedPlanHash ?? NSNull()
            return (409, body)
        }
        let body = responseView(plan)
        if ["running", "paused", "stopping"].contains(plan.status) {
            return (202, body)
        }
        return (200, body)
    }

    private func waitFor(_ plan: Plan, _ then: @escaping () -> Void) {
        guard plan.status == "running" else { return then() }
        let ms = plan.caller == nil ? HandsRules.limit("runWaitMs") : callerWaitMs
        let id = UUID()
        var timer: DispatchWorkItem?
        let finish = { [weak plan] in
            guard let plan, plan.waiters[id] != nil else { return }
            plan.waiters[id] = nil
            timer?.cancel()
            then()
        }
        plan.waiters[id] = { [weak plan] in
            guard let plan, plan.status != "running" else { return }
            finish()
        }
        timer = after(ms) { finish() }
    }

    func createPlan(_ body: Any, wait: Bool, agent: String? = nil, caller: Caller? = nil, left: (() -> Bool)? = nil, _ done: @escaping (Result<(Int, JSONObject), HandsError>) -> Void) {
        var input: JSONObject
        do { input = try HandsValidator.object("RunInput", body) } catch { return done(.failure(HandsError.invalid(error))) }
        // Older browser executors default to slow steps when this field is absent.
        input["pace"] = "fast"
        while let first = requestOrder.first, let entry = requests[first], Date().timeIntervalSince(entry.at) >= requestTTL {
            requests[first] = nil
            requestOrder.removeFirst()
        }
        // A cached result belongs to the original executor even if the default has changed.
        let seen = input.string("mode") == "preview" ? nil : (input["request_id"] as? String).flatMap { requests[$0] }
        // Reporting options never affect a replay or a request ID conflict.
        if seen == nil, input["finish_match"] != nil, input["finish_find"] == nil {
            return done(.failure(HandsError(400, "invalid_request", "finish_match requires finish_find.")))
        }
        if seen == nil, let find = input["finish_find"] as? String,
           HandsText.normalize(find).isEmpty || input.string("finish") != "look" ||
           surface(for: input["target"] as? String, wanted: input["surface"] as? String) != "mac" {
            return done(.failure(HandsError(400, "invalid_request", "finish_find needs a Mac target, finish look and nonblank text.")))
        }
        // Hash, preview, approval and dispatch all refer to the same effective shortcut.
        input["steps"] = (input["steps"] as? [JSONObject] ?? []).map { original in
            var step = original
            if let key = step["key"] as? String { step["key"] = HandsRules.chord(key) }
            return step
        }
        let mine: Caller?
        do {
            try admitWork()
            mine = try admitCaller(caller, agent: agent)
        } catch { return done(.failure(error as! HandsError)) }

        if input.string("mode") == "preview" {
            let plan = Plan(input: input)
            resolvePlan(plan) { [weak self] error in
                guard let self else { return }
                if let error { return done(.failure(error)) }
                self.setStatus(plan, "previewed")
                self.remember(plan)
                var reply = self.previewBody(plan)
                var event: JSONObject = ["plan_id": plan.planId, "intent": plan.intent, "plan_hash": plan.planHash ?? NSNull(),
                                         "verdict": reply["verdict"] ?? NSNull(), "steps": plan.preview ?? []]
                if let origin = plan.binding?["origin"] { event["origin"] = origin }
                self.emit("plan.previewed", event)
                reply["ok"] = true
                done(.success((200, reply)))
            }
            return
        }

        guard let requestId = input["request_id"] as? String else {
            return done(.failure(HandsError(400, "request_id_required", "Pass request_id so a retry never repeats an action.")))
        }
        // How a run reports (finish, finish_find, failure_context) is not part of what it does: a replay that differs only there
        // returns the earlier result, saying so.
        let bodyHash = HandsRules.requestBodyHash(input)
        if let seen {
            guard seen.bodyHash == bodyHash else {
                return done(.failure(HandsError(409, "conflict", "This request_id was already used with a different plan.")))
            }
            guard let earlier = plans[seen.planId] else {
                return done(.failure(HandsError(410, "expired", "The earlier result for this request_id is no longer kept. Use a new request_id only if you are sure it did not run.")))
            }
            let ignored = HandsRules.outputOnlyKeys.contains { HandsCanonical.encode(earlier.input[$0]) != HandsCanonical.encode(input[$0]) }
            let reply = { [weak self] () -> (Int, JSONObject)? in
                guard let self else { return nil }
                var (status, body) = self.respond(earlier)
                if ignored { body["note"] = "finish_ignored_on_replay" }
                return (status, body)
            }
            hear(earlier, mine)
            if wait { waitFor(earlier) { if let answer = reply() { done(.success(answer)) } } }
            else if let answer = reply() { done(.success(answer)) }
            return
        }
        if let active {
            let message = active.status == "waiting"
                ? "A decision is pending. Use hands_look or preview for independent work. Check hands_status before another run, or cancel with hands_stop."
                : "Another plan is running or paused."
            return done(.failure(HandsError(409, "busy", message,
                                            extra: ["plan_id": active.planId, "plan_status": active.status])))
        }

        reconcileLocalSecureInputHandback()
        if isSessionPausedByUser, !macExecutors.isEmpty {
            return done(.failure(HandsError(409, "paused_by_user", "Wait for the person to Resume or End.")))
        }
        let plan = Plan(input: input)
        plan.requestId = requestId
        plan.caller = mine
        plan.expectedPlanHash = input["expected_plan_hash"] as? String
        lastProof = nil
        active = plan
        remember(plan)
        requests[requestId] = (bodyHash, plan.planId, Date())
        requestOrder.append(requestId)
        while requests.count > maxRequests, let first = requestOrder.first {
            requests[first] = nil
            requestOrder.removeFirst()
        }
        resolvePlan(plan) { [weak self] error in
            guard let self else { return }
            if let error {
                // Nothing ran, so a retry with the same request_id may try again.
                if self.active === plan { self.active = nil }
                self.forget(plan)
                self.requests[requestId] = nil
                self.requestOrder.removeAll { $0 == requestId }
                return done(.failure(error))
            }
            var event: JSONObject = ["plan_id": plan.planId, "request_id": requestId, "intent": plan.intent,
                                     "plan_hash": plan.planHash ?? NSNull(), "verdict": plan.verdict ?? NSNull(), "steps": plan.inputSteps]
            if let origin = plan.binding?["origin"] { event["origin"] = origin }
            self.emit("plan.received", event)
            if let expected = plan.expectedPlanHash, expected != plan.planHash {
                self.finish(plan, "error", "plan_hash_mismatch")
                return done(.success(self.respond(plan)))
            }
            // `left`: the caller hung up while the Mac was checking the plan.
            if mine != nil, left?() == true {
                self.finish(plan, "stopped", "caller_gone")
                return done(.success(self.respond(plan)))
            }
            self.mind(plan)
            self.drive(plan)
            if wait { self.waitFor(plan) { done(.success(self.respond(plan))) } }
            else { done(.success(self.respond(plan))) }
        }
    }

    private func finish(_ plan: Plan, _ ended: String, _ why: String? = nil) {
        // Their takeover stopped it, not the agent.
        let theirs = ended == "stopped" && why == "stopped" && session?.string("handback") == "taken_over"
        let quiet = ended == "stopped" && why == "stopped" && plan.callerGone
        let (status, reason) = theirs ? ("stopped_by_user", "taken_over") : (ended, quiet ? "caller_gone" : why)
        plan.quiet?.cancel()
        // A finished plan's open decisions can no longer be answered.
        for decision in decisions.values where decision.planId == plan.planId && !decision.done {
            decision.resolve?("deny", "plan_finished")
        }
        // Logged and sent before anyone waiting hears the plan is done: a waiter answers on another thread.
        var event: JSONObject = ["plan_id": plan.planId, "status": status, "steps": plan.steps]
        if let reason { event["reason"] = reason }
        if let origin = plan.binding?["origin"] { event["origin"] = origin }
        if let note = plan.userNote { event["user_note"] = note }
        emit("plan.finished", event)
        setStatus(plan, status, reason)
        if active === plan { active = nil }
    }

    private func drive(_ plan: Plan) {
        drive(plan, round: 0, decided: nil)
    }

    private func drive(_ plan: Plan, round: Int, decided: String?) {
        let stopped: () -> Void = { [weak self] in self?.finish(plan, "stopped", plan.stopping == "pause" ? "paused" : "stopped") }
        if plan.stopping != nil { return stopped() }
        // Classify again against the current policy before dispatch: a deny entry or a new approval rule
        // added while the preview or a decision was pending still applies.
        let policy = self.policy.policy
        guard policy["enabled"] as? Bool == true else { return finish(plan, "stopped", "hands_off") }
        classify(plan, policy)
        if plan.verdict == "blocked", plan.reason == "secure_field" { handOver(plan) }
        if plan.verdict == "blocked" { return finish(plan, "denied", plan.reason ?? "blocked") }
        if round < 2, decided == nil, policy.string("approval") == "external", plan.verdict == "needs_decision" {
            let deadline = Self.wallMs + (policy["decision_timeout_ms"] as? Int ?? 120_000)
            decide(plan, step: nil, deadline: deadline) { [weak self] decision, reason in
                guard let self else { return }
                if plan.stopping != nil { return stopped() }
                if decision == "deny" { return self.finish(plan, "denied", reason) }
                if decision == "ask_human" { plan.handoffDeadline = deadline }
                self.drive(plan, round: round + 1, decided: decision)
            }
            return
        }
        let mode = HandsRules.trustMode(of: policy)
        let promptless = policy.string("approval") == "builtin" && mode == "promptless"
        let sensitive = (plan.preview ?? []).filter { $0.string("tier") == "submit" }.compactMap { $0["i"] as? Int }
        let everyStep = Array(1...max(1, plan.inputSteps.count))
        // The executor's own pill asks first: every step on an ask-first site or app, otherwise each sensitive step (skipped in promptless mode).
        var ask = plan.askAll ? everyStep : (promptless ? [] : sensitive)
        if policy.string("approval") == "external" {
            if decided != "ask_human" { ask = [] }
            else if ask.isEmpty { ask = everyStep }
        }
        guard let ex = executors[plan.executor ?? ""], ex.connected else { return finish(plan, "error", "executor_lost") }
        let before = owner
        owner = plan.caller
        doubt = plan.caller == nil ? nil : (plan, false)
        setStatus(plan, "running")
        var started: JSONObject = ["plan_id": plan.planId, "plan_hash": plan.planHash ?? NSNull()]
        if let origin = plan.binding?["origin"] { started["origin"] = origin }
        emit("plan.started", started)
        var command: JSONObject = ["id": Self.newId("c"), "kind": "run", "plan_id": plan.planId, "plan_hash": plan.planHash ?? "",
                                   "plan": plan.input, "approval": policy.string("approval"), "trust_mode": mode, "ask": ask]
        command["receivers"] = plan.receivers
        if plan.receivers != nil { command["run_deadline_ms"] = Int(Date().timeIntervalSince1970 * 1000) + runTimeoutMs }
        command["decision_timeout_ms"] = policy["decision_timeout_ms"] ?? 120_000
        command["decision_deadline_ms"] = plan.handoffDeadline
        // The executor refuses to run anywhere but the target the hub previewed and approved.
        if HandsValidator.defs["RunCommand"].flatMap({ ($0 as? JSONObject)?["properties"] as? JSONObject })?["binding"] != nil,
           let binding = plan.binding { command["binding"] = binding }
        send(ex, withAgent(command, ex), timeoutMs: runTimeoutMs) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let run):
                self.settled(plan, plan.caller)
                for step in run["steps"] as? [JSONObject] ?? [] {
                    if let i = step["i"] as? Int, i >= 1, i <= plan.steps.count {
                        var copy = step
                        if let note = HandsRules.sanitizeUserNote(step["user_note"] as? String) {
                            copy["user_note"] = note
                            plan.userNote = note
                        }
                        plan.steps[i - 1] = copy
                    }
                }
                if let note = HandsRules.sanitizeUserNote(run["user_note"] as? String) { plan.userNote = note }
                plan.context = run["context"] as? String
                if ex.surface == "mac" {
                    plan.returned = run["returned"] as? Bool
                    if plan.returned == false { plan.returnReason = run["return_reason"] as? String }
                }
                if plan.stopping != "stop", plan.input.string("proof") == (["done", "unconfirmed"].contains(run.string("status")) ? "final" : "on_stop") {
                    var proof = run.filter { ["image", "image_meta", "proof_error"].contains($0.key) }
                    if proof["image"] == nil, proof["proof_error"] == nil { proof["proof_error"] = "The executor returned no picture." }
                    self.lastProof = (plan.planId, proof)
                }
                var status = run.string("status")
                // An older executor can report completion after only sending input.
                if status == "done", zip(plan.inputSteps, plan.steps).contains(where: {
                    HandsRules.unconfirmed($0.0, result: $0.1, mac: plan.binding?.string("surface") == "mac")
                }) { status = "unconfirmed" }
                let final = plan.stopping == "stop" && !["stopped_by_user", "error"].contains(status) ? "stopped" : status
                self.finish(plan, final, final == "unconfirmed" ? "effect_unconfirmed" : run["reason"] as? String)
            case .failure(let error):
                // A restart or a lost executor kills the plan. A step already started stays unknown, never replayed.
                // Refused by the Mac before any step, it is whose it was. Given to the Mac without its word, nobody is sure what ran, whoever has the Mac by now.
                if error.code == "executor_error" {
                    self.settled(plan, plan.steps.allSatisfy { $0.string("status") == "not_run" } ? before : plan.caller)
                } else if plan.caller != nil {
                    plan.unsure = true
                    if !plan.steps.contains(where: { $0.string("status") == "unknown" }),
                       let next = plan.steps.firstIndex(where: { $0.string("status") == "not_run" }) {
                        plan.steps[next] = ["i": next + 1, "status": "unknown"]
                    }
                }
                self.finish(plan, plan.stopping == "stop" ? "stopped" : "error", error.code)
            }
        }
    }

    private func decide(_ plan: Plan, step: Int?, deadline: Int, _ done: @escaping (String, String) -> Void) {
        if deciders() == 0 {
            var event: JSONObject = ["plan_id": plan.planId, "source": "external", "decision": "deny", "reason": "no_decider"]
            if let step { event["step"] = step }
            emit("decision.made", event)
            return done("deny", "no_decider")
        }
        let id = Self.newId("d")
        plan.decisionId = id
        setStatus(plan, "waiting")
        let record = DecisionRecord(id: id, planId: plan.planId, planHash: plan.planHash ?? "", step: step)
        record.deadline = deadline
        record.resolve = { [weak self, weak record] decision, reason in
            guard let self, let record, !record.done else { return }
            record.done = true
            if plan.decisionId == id { plan.decisionId = nil }
            record.timer?.cancel()
            var event: JSONObject = ["decision_id": id, "plan_id": plan.planId, "source": "external", "decision": decision, "reason": reason]
            if let step { event["step"] = step }
            self.emit("decision.made", event)
            if plan.status == "waiting" { self.setStatus(plan, "running") }
            _ = self.after(60_000) { [weak self] in self?.decisions[id] = nil }
            done(decision, reason)
        }
        decisions[id] = record
        let left = deadline - Self.wallMs
        guard left > 0 else { record.resolve?("deny", "timeout"); return }
        let timer = DispatchWorkItem { [weak record] in record?.resolve?("deny", "timeout") }
        record.timer = timer
        queue.asyncAfter(wallDeadline: .now() + .milliseconds(left), execute: timer)
        var event: JSONObject = [
            "decision_id": id, "plan_id": plan.planId, "plan_hash": plan.planHash ?? NSNull(), "intent": plan.intent,
            "binding": plan.binding ?? NSNull(),
            "steps": step.map { [plan.inputSteps[$0 - 1]] } ?? plan.inputSteps,
            "background_only": plan.input["background_only"] as? Bool == true,
            "tiers": (plan.preview ?? []).map { entry -> JSONObject in
                var item: JSONObject = ["i": entry["i"] ?? 0, "tier": entry["tier"] ?? "unknown"]
                item["route"] = entry["route"]
                return item
            },
            "timeout_ms": left,
        ]
        if let step { event["step"] = step }
        emit("decision.needed", event)
    }

    private func decideLateStep(_ plan: Plan, step: Int, ex: Executor, questionId: String?, deadline: Int?) {
        let policy = self.policy.policy
        let deliverDecision: (String) -> Void = { [weak self] decision in
            guard let self, self.active === plan else { return }
            var reply: JSONObject = ["id": Self.newId("c"), "kind": "decide", "plan_id": plan.planId, "step": step,
                                     "decision": plan.stopping != nil ? "deny" : decision]
            reply["question_id"] = questionId
            self.deliver(ex, reply, front: true)
        }
        // Built-in approval asks in the executor's own pill; the hub only decides under external approval.
        guard policy.string("approval") == "external" else {
            // While the pill asks, the plan reads "waiting" so hands_run returns instead of holding the call.
            if plan.stopping == nil { setStatus(plan, "waiting", "asking_in_pill") }
            return deliverDecision("ask_human")
        }
        guard step >= 1, step <= plan.inputSteps.count else { return deliverDecision("deny") }
        let limit = Self.wallMs + (policy["decision_timeout_ms"] as? Int ?? 120_000)
        decide(plan, step: step, deadline: min(deadline ?? limit, limit)) { decision, _ in deliverDecision(decision) }
    }

    func postDecision(_ id: String, _ body: Any) throws -> JSONObject {
        let input: JSONObject
        do { input = try HandsValidator.object("DecisionInput", body) } catch { throw HandsError.invalid(error) }
        guard let record = decisions[id] else { throw HandsError(404, "unknown_decision") }
        if !record.done, Self.wallMs >= record.deadline { record.resolve?("deny", "timeout") }
        if record.done { throw HandsError(409, "already_decided") }
        guard record.planHash == input.string("plan_hash") else {
            throw HandsError(409, "plan_hash_mismatch", "The plan changed since this decision was asked.")
        }
        let decision = input.string("decision")
        let reason = input.trimmed("reason")
        record.resolve?(decision, reason.isEmpty ? "decider_\(decision)" : reason)
        return ["ok": true, "decision_id": id, "plan_id": record.planId, "decision": decision]
    }

    /// Pause or stop. Idempotent, and never queued behind anything.
    func stop(_ id: String?, _ body: Any?) throws -> JSONObject {
        let input: JSONObject
        do { input = try HandsValidator.object("StopInput", body ?? JSONObject()) } catch { throw HandsError.invalid(error) }
        let action = input.string("action")
        guard let plan = id.map({ plans[$0] }) ?? active else {
            if id != nil { throw HandsError(404, "unknown_plan") }
            return ["ok": true, "plan": NSNull(), "note": "Nothing is running."]
        }
        var reply = view(plan)
        reply["ok"] = true
        if Self.terminal.contains(plan.status) || plan.stopping == "stop" || plan.stopping == action { return reply }
        plan.stopping = action
        if let decisionId = plan.decisionId, let decision = decisions[decisionId], !decision.done {
            decision.resolve?("deny", action == "stop" ? "stopped" : "paused")
            // Resolving a pre-dispatch question finishes the plan synchronously.
            // Don't overwrite that result or send a stop for a run that never started.
            if Self.terminal.contains(plan.status) {
                reply = view(plan)
                reply["ok"] = true
                return reply
            }
        }
        if let ex = plan.executor.flatMap({ executors[$0] }) {
            deliver(ex, ["id": Self.newId("c"), "kind": "stop", "plan_id": plan.planId, "action": action], front: true)
        }
        if action == "stop" {
            // If the executor never confirms (a hung page), free the slot anyway; its late answer is ignored.
            _ = after(stopConfirmMs) { [weak self] in
                guard let self, self.active === plan else { return }
                for (commandId, item) in self.pending where item.command.string("kind") == "run" && item.command.string("plan_id") == plan.planId {
                    item.timer?.cancel()
                    self.pending[commandId] = nil
                    self.executors[item.executor]?.queue.removeAll { $0.string("id") == commandId }
                    item.done(.failure(HandsError(504, "stop_unconfirmed")))
                }
            }
            setStatus(plan, "stopping", "stopping")
        } else {
            setStatus(plan, "paused", "paused")
            emit("plan.paused", ["plan_id": plan.planId, "by": "agent"])
        }
        reply = view(plan)
        reply["ok"] = true
        return reply
    }

    /// Turning Hands off stops whatever is running.
    func stopAll() {
        sync { if let active { _ = try? stop(active.planId, ["action": "stop"]) } }
    }

    // MARK: The in-process executor's channel (no HTTP, same validation)

    func localResult(_ body: JSONObject) {
        async { try? self.result(executorPrefix: "local:", HandsValidator.object("ExecutorResult", body)) }
    }

    func localEvent(_ body: JSONObject) {
        async {
            guard let ex = self.executors["local:mac"] else { return }
            let input: JSONObject
            do { input = try HandsValidator.object("ExecutorEvent", body) }
            catch {
                Log.app.error("hands.local_event.invalid kind=\(body.string("kind"), privacy: .public) err=\(String(describing: error), privacy: .public)")
                return
            }
            do { try self.event(from: ex, input) }
            catch {
                Log.app.error("hands.local_event.rejected kind=\(input.string("kind"), privacy: .public) err=\(String(describing: error), privacy: .public)")
            }
        }
    }

    // MARK: MCP tools

    /// Hands tools appear only while Hands is on and MCP clients may drive it.
    var toolsVisible: Bool {
        let current = policy.policy
        return current["enabled"] as? Bool == true && current.string("clients") == "mcp"
    }

    static let toolDescriptors: [JSONObject] = {
        let parsed = (try? JSONSerialization.jsonObject(with: Data(HandsSchema.toolsJSON.utf8))) as? [JSONObject] ?? []
        return parsed.map { tool in
            ["name": tool["name"] ?? "", "title": tool["title"] ?? "", "description": tool["description"] ?? "",
             "inputSchema": tool["inputSchema"] ?? JSONObject()]
        }
    }()

    static let mcpPrincipal = HubPrincipal(kind: .device, id: "mcp", scopes: [.handsRead, .handsRun])

    func mcpTools(for principal: HubPrincipal) -> [JSONObject] {
        guard toolsVisible, principal.scopes.contains(.handsRead) || principal.scopes.contains(.handsRun) else { return [] }
        return Self.toolDescriptors
    }

    func callTool(_ name: String, _ args: JSONObject, agent: String? = nil, _ done: @escaping (JSONObject) -> Void) {
        func text(_ value: Any, error: Bool = false) -> JSONObject {
            let body: String
            if let string = value as? String { body = string }
            else { body = String(decoding: (try? JSONSerialization.data(withJSONObject: value, options: .withoutEscapingSlashes)) ?? Data(), as: UTF8.self) }
            var out: JSONObject = ["content": [["type": "text", "text": body]]]
            if error { out["isError"] = true }
            return out
        }
        func failure(_ error: HandsError) -> JSONObject {
            var body = error.body
            body["message"] = error.message ?? error.code
            return text(body, error: true)
        }
        async {
            do {
                // Only an agent's hands_status wakes the bar: status reads over HTTP (an executor's health check,
                // Settings) never start, extend or restart a session.
                if name == "hands_status" {
                    let input: JSONObject
                    do { input = try HandsValidator.object("StatusInput", args) } catch { return done(failure(HandsError.invalid(error))) }
                    self.touchSession()
                    return done(text(self.status(Self.mcpPrincipal, includeHidden: input["include_hidden"] as? Bool == true,
                                                 compact: input.string("detail") != "full")))
                }
                if name == "hands_stop" { return done(text(try self.stop(nil, args))) }
                if name == "hands_end_session" {
                    return self.endSession(args, agent: agent) { result in
                        switch result {
                        case .failure(let error): done(failure(error))
                        case .success(let body): done(text(body))
                        }
                    }
                }
                guard self.policy.enabled else { return done(text(["ok": false, "error": "hands_off"], error: true)) }
                switch name {
                case "hands_look":
                    self.look(args, agent: agent) { result in
                        switch result {
                        case .failure(let error): done(failure(error))
                        case .success(let look):
                            var meta = look
                            let outline = meta.removeValue(forKey: "outline") as? String ?? ""
                            let note = meta.removeValue(forKey: "note") as? String ?? ""
                            let image = meta.removeValue(forKey: "image") as? String
                            let header = String(decoding: (try? JSONSerialization.data(withJSONObject: meta, options: .withoutEscapingSlashes)) ?? Data(), as: UTF8.self)
                            var reply = text("\(header)\n\n\(outline)\n\n\(note)")
                            if let image, let range = image.range(of: "base64,") {
                                var content = reply["content"] as? [JSONObject] ?? []
                                content.append(["type": "image", "data": String(image[range.upperBound...]), "mimeType": "image/jpeg"])
                                reply["content"] = content
                            }
                            done(reply)
                        }
                    }
                case "hands_run":
                    self.createPlan(args, wait: true, agent: agent) { result in
                        switch result {
                        case .failure(let error): done(failure(error))
                        case .success(let (status, body)):
                            var fields = body
                            let image = fields.removeValue(forKey: "image") as? String
                            var reply = text(fields, error: status >= 400)
                            if let image, let range = image.range(of: "base64,") {
                                var content = reply["content"] as? [JSONObject] ?? []
                                content.append(["type": "image", "data": String(image[range.upperBound...]), "mimeType": "image/jpeg"])
                                reply["content"] = content
                            }
                            done(reply)
                        }
                    }
                default: done(text(["ok": false, "error": "unknown_tool"], error: true))
                }
            } catch let error as HandsError {
                done(failure(error))
            } catch {
                done(text(["ok": false, "error": "internal"], error: true))
            }
        }
    }

    // MARK: Routes (HubRouteProvider)

    static let forwardHeaders = ["x-forwarded-for", "x-forwarded-host", "forwarded", "x-real-ip", "tailscale-user-login", "tailscale-user-name"]

    static func response(_ status: Int, _ body: JSONObject) -> HubResponse {
        (try? HubResponse.json(body, status)) ?? HubResponse(status: status)
    }

    static func response(_ error: HandsError) -> HubResponse { response(error.status, error.body) }

    func respond(to request: HubRequest, principal: HubPrincipal) throws -> HubOutcome {
        do { return try route(request, principal) }
        catch let error as HandsError { return .response(Self.response(error)) }
        catch BridgeError.batchLimit { return .response(Self.response(HandsError(413, "too_large"))) }
        catch { return .response(Self.response(HandsError(400, "invalid_json"))) }
    }

    private func need(_ principal: HubPrincipal, _ scopes: HubScope...) throws {
        guard principal.kind == .admin || scopes.contains(where: principal.scopes.contains) else {
            throw HandsError(403, "scope", "This token lacks \(scopes.map(\.rawValue).joined(separator: " or ")).", extra: ["need": scopes.map(\.rawValue)])
        }
    }

    private func parked(_ timeout: TimeInterval, left: HandsAtomic? = nil, _ work: @escaping (@escaping (HubResponse) -> Void) -> Void) -> HubOutcome {
        .parked(timeout: timeout, timeoutResponse: Self.response(HandsError(504, "timeout"))) { [weak self] parked in
            if let left { parked.onEnd = { if $0 == .disconnected { left.value = 1 } } }
            self?.async { work { parked.complete($0) } }
        }
    }

    private func route(_ request: HubRequest, _ principal: HubPrincipal) throws -> HubOutcome {
        let path = request.url.path
        let method = request.method
        let current = policy.read().policy
        if Self.forwardHeaders.contains(where: { request.headers[$0] != nil }), current["allowRemote"] as? Bool != true {
            throw HandsError(403, "remote_refused", "Hands only answers this machine. Turn on \"Allow Hands from paired devices\" to change that.")
        }
        let enabled = current["enabled"] as? Bool == true
        let executorRoute = HandsOrigin.isExecutorPath(path)

        if method == "GET", path == "/v1/hands/status" {
            try need(principal, .handsRead)
            return .response(Self.response(200, sync { status(principal, includeHidden: request.url.queryItems?.contains { $0.name == "include_hidden" && $0.value == "1" } == true) }))
        }
        if method == "POST", path == "/v1/hands/tokens" {
            guard principal.kind == .admin else { throw HandsError(403, "scope", "This token lacks admin.", extra: ["need": ["admin"]]) }
            let input: JSONObject
            do { input = try HandsValidator.object("TokenCreateInput", try request.json()) } catch let error as HandsValidator.Failure { throw HandsError.invalid(error) }
            let created = try tokens.create(scopes: input["scopes"] as? [String] ?? [], ttlMs: input["ttl_ms"] as? Int ?? 86_400_000,
                                            label: input.string("label"), surface: input["surface"] as? String)
            var body = created
            body["ok"] = true
            return .response(Self.response(201, body))
        }
        let planMatch = path.wholeMatch(of: #/\/v1\/hands\/plans\/(p_[a-f0-9]{12})(\/stop)?/#)
        // Stop and reading a plan always work, even after Hands was turned off.
        if let planMatch, method == "POST", planMatch.output.2 != nil {
            try need(principal, .handsRun)
            let body = try request.json()
            return .response(Self.response(200, try sync { try stop(String(planMatch.output.1), body) }))
        }
        if let planMatch, method == "GET", planMatch.output.2 == nil {
            try need(principal, .handsRun, .handsRead)
            let caller = try Caller(request.url)
            let body = try sync { try getPlan(String(planMatch.output.1), caller: caller) }
            return .response(Self.response(200, body))
        }
        // Ending a session always works, like a stop, even after Hands was turned off.
        if method == "POST", path == "/v1/hands/session/end" {
            try need(principal, .handsRun)
            let body = try request.json(), caller = try Caller(request.url)
            return parked(Double(commandTimeoutMs) / 1000 + 5) { [weak self] reply in
                self?.endSession(body, caller: caller) { result in
                    switch result {
                    case .success(let body): reply(Self.response(200, body))
                    case .failure(let error): reply(Self.response(error))
                    }
                }
            }
        }
        // Resume is the person's: an agent's token never takes the Mac back.
        if method == "POST", path == "/v1/hands/session/resume" {
            try need(principal, .handsDecide)
            let body = try request.json()
            return parked(Double(commandTimeoutMs) / 1000 + 5) { [weak self] reply in
                self?.resumeSession(body) { result in
                    switch result {
                    case .success(let body): reply(Self.response(200, body))
                    case .failure(let error): reply(Self.response(error))
                    }
                }
            }
        }
        // So are the bar's own buttons, for an app that may press Resume.
        if method == "POST", path == "/v1/hands/session/press" {
            try need(principal, .handsDecide)
            let body = try request.json()
            return parked(Double(commandTimeoutMs) / 1000 + 5) { [weak self] reply in
                self?.pressBar(body) { result in
                    switch result {
                    case .success(let body): reply(Self.response(200, body))
                    case .failure(let error): reply(Self.response(error))
                    }
                }
            }
        }
        if method == "POST", path == HandsOrigin.enrollPath {
            // Foveo for Chrome's Hands switch: the person turned Hands on in the popup. Only the admin
            // token (held by a browser paired on this machine) may do this, and only from an extension,
            // so a web page can never turn Hands on or pin itself.
            // A Connect link from Foveo for Mac (already spent at the door) stands in for the admin token.
            guard principal.kind == .admin || principal.kind == .connectLink else {
                throw HandsError(403, "scope", "This token lacks admin.", extra: ["need": ["admin"]])
            }
            guard let extensionId = HandsOrigin.extensionID(origin: request.headers["origin"]) else {
                throw HandsError(403, "origin_refused", "Only Foveo for Chrome can turn Hands on this way.")
            }
            _ = try request.json()
            let (created, replaced) = try tokens.enroll(extensionId: extensionId, ttlMs: Self.chromeTokenTtlMs,
                                                        label: Self.chromeLabel)
            // The browser it replaces stops listening now, so nothing new can reach a revoked token.
            forget(executorsOf: replaced)
            return .response(Self.response(201, ["ok": true, "token": created["token"] ?? "", "expires_at": created["expires_at"] ?? "",
                                                 "extension_id": extensionId]))
        }
        if method == "POST", path == "/v1/hands/executor/leave" {
            // The Hands switch turned off: Hands stops on this hub and the executor token is revoked.
            try need(principal, .handsExecutor)
            _ = try request.json()
            // A leave from a token replaced while its body was in flight must not turn off the newer enrollment.
            guard request.revalidate?() ?? true else { throw HandsError(401, "unauthorized", "This executor token was replaced.") }
            if enabled { try policy.write(["enabled": false], store: tokens.store) }
            // The person turned Hands off in Chrome: that ends the session too, until Hands is turned on again.
            sync { switchedOff() }
            stopAll()
            if principal.kind != .admin { try tokens.revoke(id: principal.id) }
            return .response(Self.response(200, ["ok": true, "enabled": false]))
        }
        // While Hands is off an executor may still finish tearing down the plan it was running.
        if !enabled, executorRoute {
            try need(principal, .handsExecutor)
            if method == "GET", path == "/v1/hands/executor/poll" {
                guard let command = sync({ teardown(principal) }) else { throw HandsError(403, "hands_off") }
                return .response(Self.response(200, command))
            }
            if method == "POST", path == "/v1/hands/executor/result" {
                let body = try request.json()
                try sync { try result(principal, body) }
                return .response(Self.response(200, ["ok": true]))
            }
        }
        guard enabled else { throw HandsError(403, "hands_off", "Hands is off. Turn it on with foveo hands config --enable.") }

        if method == "POST", path == "/v1/hands/look" {
            try need(principal, .handsRead)
            let body = try request.json(), caller = try Caller(request.url)
            return parked(Double(commandTimeoutMs) / 1000 + 5) { [weak self] reply in
                guard let self else { return }
                guard self.policy.enabled else { return reply(Self.response(HandsError(403, "hands_off"))) }
                self.look(body, caller: caller) { result in
                    switch result {
                    case .success(var look): look["ok"] = true; reply(Self.response(200, look))
                    case .failure(let error): reply(Self.response(error))
                    }
                }
            }
        }
        if method == "POST", path == "/v1/hands/plans" {
            try need(principal, .handsRun)
            let wait = request.url.queryItems?.first { $0.name == "wait" }?.value == "1"
            let body = try request.json(), caller = try Caller(request.url)
            let left = HandsAtomic(0)
            return parked(Double(HandsRules.limit("runWaitMs") + commandTimeoutMs) / 1000 + 5, left: left) { [weak self] reply in
                guard let self else { return }
                guard self.policy.enabled else { return reply(Self.response(HandsError(403, "hands_off"))) }
                self.createPlan(body, wait: wait, caller: caller, left: { left.value == 1 }) { result in
                    switch result {
                    case .success(let (status, body)): reply(Self.response(status, body))
                    case .failure(let error): reply(Self.response(error))
                    }
                }
            }
        }
        if method == "POST", let match = path.wholeMatch(of: #/\/v1\/hands\/decisions\/(d_[a-f0-9]{12})/#) {
            try need(principal, .handsDecide)
            let body = try request.json()
            return .response(Self.response(200, try sync { try postDecision(String(match.output.1), body) }))
        }
        if method == "GET", path == "/v1/hands/events" {
            try need(principal, .handsRead, .handsDecide)
            let last = request.headers["last-event-id"]?.trimmingCharacters(in: .whitespaces)
                ?? request.url.queryItems?.first { $0.name == "last_event_id" }?.value
            try sync { if subscribers.count >= maxSubscribers { throw HandsError(503, "too_many_subscribers") } }
            let valid = request.revalidate ?? { true }
            return .stream { [weak self] stream in
                self?.async { try? self?.subscribe(stream, principal: principal, valid: valid, lastEventId: last) }
            }
        }
        if method == "GET", path == "/v1/hands/executor/poll" {
            try need(principal, .handsExecutor)
            let raw = request.url.queryItems?.first { $0.name == "surface" }?.value ?? "browser"
            guard ["browser", "mac"].contains(raw) else { throw HandsError(400, "invalid_surface") }
            let rawLabel = request.url.queryItems?.first { $0.name == "label" }?.value ?? "Executor"
            let cleaned = String(rawLabel.filter { $0.isLetter || $0.isNumber || " _.:-".contains($0) }.prefix(60))
            let label = cleaned.isEmpty ? "Executor" : cleaned
            return .parked(timeout: Double(Self.pollParkMs) / 1000 + 2, timeoutResponse: HubResponse(status: 204)) { [weak self] parked in
                guard let self else { return }
                self.async {
                    do {
                        let (ex, token) = try self.poll(principal, surface: raw, label: label) { command in
                            parked.complete(command.map { Self.response(200, $0) } ?? HubResponse(status: 204))
                        }
                        guard let token else { return }
                        // The poll parks for the schema's 25 s, under the hub's own cap.
                        let timer = self.after(Self.pollParkMs) { [weak self, weak ex] in
                            if let ex { self?.pollEnded(ex, token: token, disconnected: false) }
                        }
                        parked.onEnd = { [weak self, weak ex] end in
                            timer.cancel()
                            self?.async { if let ex { self?.pollEnded(ex, token: token, disconnected: end == .disconnected) } }
                        }
                    } catch let error as HandsError {
                        parked.complete(Self.response(error))
                    } catch {
                        parked.complete(Self.response(HandsError(500, "internal")))
                    }
                }
            }
        }
        if method == "POST", path == "/v1/hands/executor/result" {
            try need(principal, .handsExecutor)
            let body = try request.json()
            try sync { try result(principal, body) }
            return .response(Self.response(200, ["ok": true]))
        }
        if method == "POST", path == "/v1/hands/executor/event" {
            try need(principal, .handsExecutor)
            let body = try request.json()
            try sync { try event(principal, body) }
            return .response(Self.response(200, ["ok": true]))
        }
        throw HandsError(404, "not_found")
    }

    /// The MCP side of the provider: Hands tools on `/mcp`, listed and called on this hub.
    func mcp(_ message: JSONObject, principal: HubPrincipal, agent: String?) -> HubOutcome? {
        guard message.string("method") == "tools/call", let params = message["params"] as? JSONObject,
              case let name = params.string("name"), name.hasPrefix("hands_"), toolsVisible,
              principal.scopes.contains(.handsRun) || principal.scopes.contains(.handsRead) else { return nil }
        let id = message["id"] ?? NSNull()
        let args = params["arguments"] as? JSONObject ?? [:]
        return parked(Double(HandsRules.limit("runWaitMs") + commandTimeoutMs) / 1000 + 5) { [weak self] reply in
            self?.callTool(name, args, agent: agent) { result in
                reply(Self.response(200, ["jsonrpc": "2.0", "id": id, "result": result]))
            }
        }
    }
}

/// What the hub needs from the in-process Mac executor.
protocol HandsLocalExecutor: AnyObject {
    var label: String { get }
    /// Controllable Mac windows, as ControlTarget objects.
    func targets() -> [JSONObject]
    /// Whether this executor can address `target` (including attached sheets or child panels of its windows).
    func ownsTarget(_ target: String) -> Bool
    /// One executor command. Answers go back through `HandsHub.localResult` and `localEvent`.
    func receive(_ command: JSONObject)
}

extension HandsLocalExecutor {
    func ownsTarget(_ target: String) -> Bool {
        targets().contains(where: { $0.string("id") == target })
    }
}
