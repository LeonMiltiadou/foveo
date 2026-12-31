import AppKit
import Carbon
import Testing
@testable import FoveoKit

/// `clients: driver-only`: once the person touches their Mac, it is theirs until they press Resume.
@MainActor
struct HandsHoldTests {
    init() { Outside.makeInert() }

    private final class Lock: @unchecked Sendable {
        private let cell = HandsAtomic(0)
        var on: Bool { get { cell.value == 1 } set { cell.value = newValue ? 1 : 0 } }
    }

    private struct Rig {
        let hub: HandsTestHub
        let executor: HandsMacExecutor
        let session: HandsSession
        let sink: HandsLocalSink
        let screen = Lock()

        @MainActor init(clients: String = "driver-only") async throws {
            hub = try await HandsTestHub()
            try hub.policy(["enabled": true, "clients": clients])
            executor = HandsMacExecutor(liveInput: false)
            session = HandsSession()
            executor.session = session
            executor.screenLocked = { [screen] in screen.on }
            session.emit = { [weak executor] in executor?.sessionChanged($0) }
            sink = HandsLocalSink(hub: hub.hands)
            executor.sink = sink
            executor.setPolicy(hub.hands.policy)
            hub.hands.attach(executor)
        }

        var file: URL { HandsHold.file(in: hub.hands.policy) }

        /// A plan as one of the wrapper's chats reads it.
        func read(_ plan: JSONObject, as caller: String = "chat:1") async throws -> JSONObject {
            try await send("plans/" + plan.string("plan_id"), nil, [.handsRead, .handsRun], caller).body
        }

        func post(_ path: String, _ body: JSONObject, scopes: [HubScope] = [.handsRead, .handsRun], as caller: String = "chat:1") async throws -> (status: Int, body: JSONObject) {
            try await send(path, body, scopes, caller)
        }

        private func send(_ path: String, _ body: JSONObject?, _ scopes: [HubScope], _ caller: String) async throws -> (status: Int, body: JSONObject) {
            let token = try hub.hands.tokens.create(scopes: scopes.map(\.rawValue), ttlMs: 60_000, label: "hold test").string("token")
            var request = URLRequest(url: try #require(URL(string: "v1/hands/" + path + (path.contains("?") ? "&" : "?") + "caller=" + caller + "&caller_name=Chat", relativeTo: hub.inbox.url)), timeoutInterval: 15)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            if let body {
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, response) = try await BridgeClient.session.data(for: request)
            return (try #require(response as? HTTPURLResponse).statusCode, (try? JSONSerialization.jsonObject(with: data) as? JSONObject) ?? [:])
        }

        func plan(_ id: String, ms: Int = 10) async throws -> (status: Int, body: JSONObject) {
            try await post("plans?wait=1", ["intent": "Wait", "target": "mac", "request_id": id, "finish": "none", "steps": [["do": "wait", "ms": ms]]])
        }

        func resume(_ hold: String) async throws -> (status: Int, body: JSONObject) {
            try await post("session/resume", ["hold": hold], scopes: [.handsDecide])
        }

        /// The hold as an agent's status shows it, once it is another than `old`.
        func hold(after old: String = "") async throws -> JSONObject {
            for _ in 0..<200 {
                let session = try await hub.inbox.call("v1/hands/status")["session"] as? JSONObject
                if let hold = session?["hold"] as? JSONObject, hold.string("id") != old { return hold }
                try await Task.sleep(for: .milliseconds(15))
            }
            Issue.record("no hold")
            return [:]
        }
    }

    private func until(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(15)) }
        #expect(done(), "\(what)")
    }

    private func click(at point: CGPoint = CGPoint(x: 1500, y: 300), pid: Int64 = 8002) -> CGEvent {
        let event = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)!
        event.setIntegerValueField(.eventTargetUnixProcessID, value: pid)
        return event
    }

    private func move(by dx: Double) -> CGEvent {
        let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: 900, y: 700), mouseButton: .left)!
        event.setDoubleValueField(.mouseEventDeltaX, value: dx)
        return event
    }

    // MARK: The gate

    @Test func anyUseOfTheMacTakesItForGood() {
        let scroll = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -12, wheel2: 0, wheel3: 0)!
        let key = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_A), keyDown: true)!
        let touches: [(CGEventType, CGEvent, HandsGate.Reason)] = [
            (.leftMouseDown, click(), .click), (.keyDown, key, .key), (.scrollWheel, scroll, .scroll), (.mouseMoved, move(by: 30), .pointer),
        ]
        for (type, event, why) in touches {
            // Working in the background of another app, and thinking between two plans.
            for between in [false, true] {
                let gate = HandsGate()
                gate.handsOver = true
                #expect(gate.begin())
                gate.setScrollZones([CGRect(x: 0, y: 0, width: 800, height: 600)])
                gate.backgroundWork(in: 8001)
                if between { gate.end(watch: true) }
                gate.anchor(CGPoint(x: 100, y: 100))
                #expect(gate.observe(type: type, event: event) == .paused(why), "\(why) between plans: \(between)")
                #expect(gate.current == .taken && gate.isStopped && gate.stoppedByPerson)
                // The plan ending, the agent and the ordinary Resume all leave it theirs.
                gate.end(watch: true)
                #expect(!gate.begin() && !gate.resume() && !gate.pauseByAgent())
                #expect(gate.current == .taken)
                let count = gate.observe().pauses
                #expect(!gate.giveBack(at: count - 1))
                #expect(gate.giveBack(at: count) && gate.current == .watching && gate.begin())
            }
        }
    }

    @Test func movingToAnAnswerIsNotATakeoverButLockAndSleepAlwaysAre() {
        let gate = HandsGate()
        gate.handsOver = true
        #expect(!gate.take(.sleep) && gate.current == .idle, "No session, nothing to take.")
        gate.begin()
        gate.anchor(CGPoint(x: 100, y: 100))
        gate.ask()
        #expect(gate.observe(type: .mouseMoved, event: move(by: 30)) == .ignored)
        #expect(gate.current == .asking)
        #expect(gate.observe(type: .leftMouseDown, event: click()) == .paused(.click))
        // A second touch changes nothing; a lock makes the Resume they could have sent before it too old.
        let count = gate.observe().pauses
        #expect(!gate.take(.key) && gate.observe().pauses == count)
        #expect(gate.take(.lock) && !gate.giveBack(at: count) && gate.current == .taken)
        gate.end()
        #expect(gate.current == .idle)
    }

    @Test func aTouchCountsWhileAnAgentsStopUnwindsAndResumeLeavesTimeToMoveOffTheBar() {
        let gate = HandsGate()
        gate.handsOver = true
        gate.begin()
        gate.stop(byYou: false, .agent)
        #expect(gate.observe(type: .leftMouseDown, event: click()) == .paused(.click) && gate.current == .taken)
        #expect(gate.giveBack(at: gate.observe().pauses) && gate.begin())
        gate.anchor(CGPoint(x: 100, y: 100))
        #expect(gate.observe(type: .mouseMoved, event: move(by: 30)) == .ignored && gate.isRunning)
        #expect(gate.observe(type: .mouseMoved, event: move(by: 30), now: HandsClockNs.now() + 2 * HandsGate.pillGraceNs) == .paused(.pointer))
        // Pressed on their phone, there is no bar to move off: the first move counts.
        #expect(gate.giveBack(at: gate.observe().pauses, fromTheBar: false) && gate.begin())
        gate.anchor(CGPoint(x: 100, y: 100))
        #expect(gate.observe(type: .mouseMoved, event: move(by: 30)) == .paused(.pointer))
    }

    // MARK: Through the hub

    @Test(.timeLimit(.minutes(1))) func aHoldThatCouldNotBeSavedIsTriedAgain() async throws {
        let rig = try await Rig()
        defer { rig.hub.stop() }
        _ = try await rig.plan("first")
        try FileManager.default.createDirectory(at: rig.file.appendingPathComponent("in the way"), withIntermediateDirectories: true)
        rig.executor.gate.take(.key)
        let hold = try await rig.hold()
        try FileManager.default.removeItem(at: rig.file)
        try await until("saved") { (try? Data(contentsOf: rig.file)) != nil }
        #expect(HandsHold.load(from: rig.hub.hands.policy)?.id == hold.string("id"))
    }

    @Test(.timeLimit(.minutes(1))) func aTouchEndsThePlanAndOnlyTheirResumeLetsTheNextOneRun() async throws {
        let rig = try await Rig()
        defer { rig.hub.stop() }
        #expect(try await rig.plan("first").body.string("status") == "done")
        #expect(rig.executor.gate.current == .watching)

        async let running = rig.plan("second", ms: 8000)
        try await until("running") { rig.executor.isBusy && rig.executor.gate.isRunning }
        rig.executor.gate.observe(type: .leftMouseDown, event: click())
        let stopped = try await running
        #expect(stopped.body.string("status") == "stopped_by_user" && stopped.body.string("reason") == "taken_over", "\(stopped)")
        let first = try await rig.hold()
        #expect(first.string("reason") == "click")
        #expect(rig.session.snapshot.title == "Your turn")
        let mode = try FileManager.default.attributesOfItem(atPath: rig.file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        // The agent cannot look, run, end the session or resume.
        for (path, body) in [("look", ["target": "mac"]), ("session/end", [:])] as [(String, JSONObject)] {
            #expect(try await rig.post(path, body).body.string("error") == "paused_by_user", "\(path)")
        }
        #expect(try await rig.plan("third").body.string("error") == "paused_by_user")
        #expect(try await rig.post("session/resume", ["hold": first.string("id")]).status == 403)
        // Nor by going round the hub's own check.
        #expect(try rig.executor.run(["plan_id": "p", "plan": ["target": "mac", "steps": [["do": "wait", "ms": 1]]] as JSONObject]).string("reason") == "taken_over")
        #expect(throws: HandsMacExecutor.Failure.self) { try rig.executor.whileFree { [:] } }

        // A lock replaces the hold, so the Resume they saw earlier is too old. A locked Mac never resumes.
        rig.screen.on = true
        rig.executor.gate.take(.lock)
        let second = try await rig.hold(after: first.string("id"))
        #expect(try await rig.resume(first.string("id")).body.string("error") == "not_held")
        #expect(try await rig.resume(second.string("id")).body.string("error") == "screen_locked")
        rig.screen.on = false
        let resumed = try await rig.resume(second.string("id"))
        #expect(resumed.status == 200, "\(resumed)")
        #expect(!FileManager.default.fileExists(atPath: rig.file.path))
        try await until("thinking") { rig.session.snapshot.state == .thinking }
        #expect(try await rig.resume(second.string("id")).body.string("error") == "not_held")
        #expect(try await rig.plan("fourth").body.string("status") == "done")
    }

    @Test func nothingReadAsTheyTookTheMacReachesTheAgent() throws {
        let executor = HandsMacExecutor(liveInput: false)
        let gate = executor.gate
        gate.handsOver = true
        gate.begin()
        let read: JSONObject = ["status": "done", "context": "their window", "image": "picture", "image_meta": [:] as JSONObject,
                                "steps": [["i": 1, "status": "ok", "near": "their button", "hit": ["name": "theirs"]] as JSONObject]]
        #expect(executor.withoutTheirs(read).string("context") == "their window")
        #expect(throws: Never.self) { try executor.whileFree { read } }
        // Taken and given back while a look was reading.
        #expect(throws: HandsMacExecutor.Failure.self) {
            try executor.whileFree {
                gate.take(.click)
                #expect(gate.giveBack(at: gate.observe().pauses))
                return read
            }
        }
        gate.take(.click)
        let kept = executor.withoutTheirs(read)
        #expect(kept.string("status") == "done" && !kept.string("context").contains("their window"))
        #expect(kept["image"] == nil && kept["image_meta"] == nil)
        for reason in ["", "taken_over"] {
            var stopped = read
            stopped["reason"] = reason
            let step = try #require((executor.withoutTheirs(stopped)["steps"] as? [JSONObject])?.first)
            #expect(step.keys.sorted() == ["i", "status"], "\(reason)")
        }
        // A password's own explanation holds nothing of theirs.
        #expect(executor.withoutTheirs(["reason": "secure_field", "context": "why"]).string("context") == "why")
    }

    @Test(.timeLimit(.minutes(1))) func aTouchBetweenPlansCountsAndTheBarsResumeWorks() async throws {
        let rig = try await Rig()
        defer { rig.hub.stop() }
        _ = try await rig.plan("first")
        rig.executor.gate.observe(type: .leftMouseDown, event: click())
        _ = try await rig.hold()
        rig.executor.resumePressed()
        try await until("resumed") { rig.executor.gate.current == .watching && rig.session.snapshot.state == .thinking }
        #expect(try await rig.plan("second").body.string("status") == "done")
        // End is theirs too, and leaves nothing behind.
        rig.executor.gate.observe(type: .leftMouseDown, event: click())
        try await until("taken again") { rig.session.snapshot.handbackKind == .takenOver }
        rig.executor.endPressed()
        try await until("ended") { rig.executor.gate.current == .idle && [.ended, .off].contains(rig.session.snapshot.state) }
        #expect(!FileManager.default.fileExists(atPath: rig.file.path))
    }

    @Test(.timeLimit(.minutes(1))) func aRestartKeepsTheMacTheirs() async throws {
        for saved in [try JSONEncoder().encode(HandsHold(id: "h_saved", reason: "click", at: HandsClock.now())), Data("{".utf8)] {
            let rig = try await Rig()
            defer { rig.hub.stop() }
            try PrivateFile.write(saved, to: rig.file)
            // The app starts again: the same saved record, and a new executor.
            let next = HandsMacExecutor(liveInput: false), session = HandsSession()
            next.session = session
            session.emit = { [weak next] in next?.sessionChanged($0) }
            next.screenLocked = { false }
            next.setPolicy(rig.hub.hands.policy)
            next.sink = rig.sink
            rig.hub.hands.attach(next)
            next.announceSession()
            let hold = try await rig.hold()
            #expect(saved.count < 5 ? !hold.string("id").isEmpty : hold.string("id") == "h_saved")
            try await until("bar") { session.snapshot.title == "Your turn" }
            #expect(try await rig.plan("early").body.string("error") == "paused_by_user")
            #expect(try await rig.resume(hold.string("id")).status == 200)
            #expect(try await rig.plan("after").body.string("status") == "done")
        }
    }

    @Test(.timeLimit(.minutes(1))) func aResumeNeedsFoveoToSeeThemAndTheLastPlanGone() async throws {
        let rig = try await Rig()
        defer { rig.hub.stop() }
        let seen = Lock()
        rig.executor.watchOverride = { seen.on }
        // Nothing runs unseen, and the Mac is theirs until it can be seen again.
        #expect(try await rig.plan("unseen").body.string("status") == "denied")
        let hold = try await rig.hold()
        #expect(hold.string("reason") == "unwatched")
        #expect(try await rig.resume(hold.string("id")).body.string("error") == "takeover_unavailable")
        seen.on = true
        #expect(try await rig.resume(hold.string("id")).status == 200)
        // A Resume while the last plan is still stopping does nothing, then or later.
        rig.executor.gate.take(.key)
        let next = try await rig.hold(after: hold.string("id"))
        rig.executor.stateLock.withLock { rig.executor.current = "p_stopping" }
        #expect(try await rig.resume(next.string("id")).body.string("error") == "busy")
        rig.executor.resumePressed()
        try await until("the bar says why") { rig.session.snapshot.detail == HandsMacExecutor.stillYours["busy"] }
        rig.executor.stateLock.withLock { rig.executor.current = nil }
        #expect(rig.executor.gate.current == .taken)
        #expect(try await rig.resume(next.string("id")).status == 200)
    }

    @Test func chromeWindowsAreOrdinaryWithDriverOnly() async throws {
        let rig = try await Rig()
        defer { rig.hub.stop() }
        rig.executor.setChromeHands { true }
        #expect(!rig.executor.chromeHands)
        try rig.hub.policy(["clients": "mcp"])
        #expect(rig.executor.chromeHands)
    }

    @Test(.timeLimit(.minutes(1))) func aFirstPlanWithNobodyThereLeavesTheMacTheirs() async throws {
        for why in ["lock", "sleep"] {
            let rig = try await Rig()
            defer { rig.hub.stop() }
            rig.screen.on = why == "lock"
            rig.executor.asleep.value = why == "sleep" ? 1 : 0
            #expect(try await rig.plan("away").body.string("reason") == "screen_locked", "\(why)")
            let hold = try await rig.hold()
            #expect(hold.string("reason") == why)
            // Unlocking or waking is not a Resume.
            rig.screen.on = false
            rig.executor.asleep.value = 0
            #expect(try await rig.plan("back").body.string("error") == "paused_by_user")
            #expect(try await rig.resume(hold.string("id")).status == 200)
            #expect(try await rig.plan("resumed").body.string("status") == "done")
        }
    }

    @Test(.timeLimit(.minutes(1))) func anotherExecutorPosingAsTheMacCannotMoveIt() async throws {
        let rig = try await Rig()
        defer { rig.hub.stop() }
        #expect(try await rig.plan("first").body.string("status") == "done")
        rig.executor.gate.observe(type: .leftMouseDown, event: click())
        let hold = try await rig.hold()
        // A pass that was not made for the Mac is turned away at the door, whatever the mode, so it can say nothing.
        let made = try rig.hub.hands.tokens.create(scopes: ["hands:executor"], ttlMs: 60_000, label: "pose")
        func pose(_ path: String, _ body: JSONObject? = nil) throws -> URLRequest {
            var request = URLRequest(url: try #require(URL(string: "v1/hands/executor/" + path, relativeTo: rig.hub.inbox.url)), timeoutInterval: 30)
            request.setValue("Bearer " + made.string("token"), forHTTPHeaderField: "Authorization")
            if let body {
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            return request
        }
        for mode in ["mcp", "driver-only"] {
            try rig.hub.policy(["clients": mode])
            let turnedAway = try await BridgeClient.session.data(for: pose("poll?surface=mac&label=Pose")).1 as? HTTPURLResponse
            #expect(turnedAway?.statusCode == 403, "\(mode)")
            let claim = try await BridgeClient.session.data(for: pose("event", ["kind": "session.state", "state": "thinking"])).1 as? HTTPURLResponse
            #expect(claim?.statusCode == 409, "\(mode)")
        }
        #expect(try await rig.hold().string("id") == hold.string("id"), "The hub still knows he has it.")
        let plan = try await rig.plan("after-the-pose").body
        #expect(plan.string("error") == "paused_by_user", "\(plan)")
        #expect(try await rig.post("look", ["target": "mac"]).status != 200)
        #expect(rig.executor.gate.current == .taken && FileManager.default.fileExists(atPath: rig.file.path))
        // Only their Resume, for the hold the Mac itself kept, moves it again.
        #expect(try await rig.resume(hold.string("id")).status == 200)
        #expect(try await rig.plan("resumed").body.string("status") == "done")
    }

    @Test(.timeLimit(.minutes(1))) func aCallerThatGoesQuietStopsTheMacAndTheSessionStaysItsOwn() async throws {
        let rig = try await Rig()
        defer { rig.hub.stop() }
        let started = try await rig.plan("long", ms: 10_000)
        #expect(started.status == 202 && started.body.string("status") == "running", "\(started)")
        // Someone else asking about it does not count.
        var plan = started.body
        for _ in 0..<100 where ["running", "stopping"].contains(plan.string("status")) {
            try await Task.sleep(for: .milliseconds(100))
            plan = try await rig.read(started.body, as: "chat:2")
        }
        #expect(plan.string("status") == "stopped" && plan.string("reason") == "caller_gone", "\(plan)")
        #expect(!rig.executor.isBusy && rig.executor.gate.current == .watching)
        let other = try await rig.post("look", ["target": "mac"], as: "chat:2").body
        #expect(other.string("error") == "busy" && (other["held_by"] as? JSONObject)?.string("id") == "chat:1", "\(other)")
        #expect(try await rig.post("session/end", [:]).status == 200)
        #expect(try await rig.post("look", ["target": "mac"], as: "chat:2").body.string("error") != "busy")
    }

    @Test(.timeLimit(.minutes(1))) func aLostLinkKeepsTheMacTheirsUntilTheRunIsOver() async throws {
        let rig = try await Rig()
        defer { rig.hub.stop() }
        let started = try await rig.plan("long", ms: 6_000).body
        #expect(started.string("status") == "running" && rig.executor.isBusy, "\(started)")
        rig.hub.hands.attach(nil)
        #expect(try await rig.read(started).string("reason") == "executor_lost")
        #expect(try await rig.plan("long", ms: 6_000).body["needs_check"] as? Bool == true, "Its caller hears that nobody is sure.")
        func other() async throws -> String { try await rig.post("look", ["target": "mac"], as: "chat:2").body.string("error") }
        #expect(try await other() == "busy")
        #expect(try await rig.post("session/end", [:]).body.string("error") == "no_executor", "Nobody can say it stopped.")
        #expect(try await other() == "busy")
        // Back while the run still goes on. An old report settles nothing: the hub asks, and the Mac answers once it is over.
        rig.hub.hands.attach(rig.executor)
        rig.executor.announceSession()
        while rig.executor.isBusy {
            let said = try await other()
            #expect(said == "busy" || !rig.executor.isBusy)
            try await Task.sleep(for: .milliseconds(200))
        }
        var said = "busy"
        for _ in 0..<80 where said == "busy" {
            try await Task.sleep(for: .milliseconds(200))
            said = try await other()
        }
        #expect(said != "busy")
    }

    /// A decider listening, as a wrapper with its own Allow would, and one app a plan can open.
    private struct Asking {
        let rig: Rig
        let decide: String
        let opens: HandsAtomic
        let listening: Task<Void, any Error>

        @MainActor init(_ rig: Rig) async throws {
            let opens = HandsAtomic(0)
            try rig.hub.policy(["approval": "external", "decide_on": "every_plan"])
            let app = HandsApps.Found(url: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"), bundle: "com.apple.finder", name: "Finder")
            rig.executor.opener = HandsOpener(find: { _ in app }, app: { _ in opens.value += 1; return .success([99999]) },
                                              url: { _ in .failure(.init(code: "live_input_off")) },
                                              reopen: { _ in .failure(.init(code: "live_input_off")) }, running: { _ in true })
            let decide = try rig.hub.hands.tokens.create(scopes: ["hands:decide"], ttlMs: 60_000, label: "decider").string("token")
            var stream = URLRequest(url: try #require(URL(string: "v1/hands/events", relativeTo: rig.hub.inbox.url)), timeoutInterval: 60)
            stream.setValue("Bearer " + decide, forHTTPHeaderField: "Authorization")
            let (events, _) = try await BridgeClient.session.bytes(for: stream)
            (self.rig, self.decide, self.opens) = (rig, decide, opens)
            listening = Task { for try await _ in events {} }
        }

        /// A plan waiting for their Allow.
        func plan(_ id: String) async throws -> JSONObject {
            let waiting = try await rig.post("plans?wait=1", ["intent": "Open", "target": "mac", "request_id": id, "finish": "none",
                                                              "steps": [["do": "open", "app": "Finder"]]]).body
            #expect(waiting.string("status") == "waiting", "\(waiting)")
            return waiting
        }

        func allow(_ waiting: JSONObject) async throws -> Int {
            try await rig.post("decisions/" + waiting.string("decision_id"), ["decision": "allow", "plan_hash": waiting.string("plan_hash")],
                               scopes: [.handsDecide]).status
        }

        /// How a plan ended.
        func end(_ waiting: JSONObject) async throws -> JSONObject {
            for _ in 0..<400 {
                let plan = try await rig.read(waiting)
                if !["waiting", "running", "stopping"].contains(plan.string("status")) { return plan }
                try await Task.sleep(for: .milliseconds(15))
            }
            Issue.record("the plan never ended")
            return [:]
        }
    }

    @Test(.timeLimit(.minutes(1))) func allowOnAFreeMacRunsTheFirstPlanOnceAndThenWatches() async throws {
        // They clicked their way to Allow, or unlocked the Mac first. Nothing had moved, so Allow is their go-ahead.
        for locked in [false, true] {
            let rig = try await Rig()
            defer { rig.hub.stop() }
            let asking = try await Asking(rig)
            defer { asking.listening.cancel() }
            rig.screen.on = locked
            let first = try await asking.plan("first")
            rig.screen.on = false
            rig.executor.gate.observe(type: .leftMouseDown, event: click())
            #expect(rig.executor.gate.current == .idle && asking.opens.value == 0)
            #expect(try await asking.allow(first) == 200)
            _ = try await asking.end(first)
            #expect(try await asking.allow(first) == 409)
            #expect(asking.opens.value == 1, "locked \(locked)")
            // Once it has moved, a lock makes the Mac theirs, and Allow never takes it back.
            let second = try await asking.plan("second")
            rig.executor.gate.take(.lock)
            #expect(try await rig.hold().string("reason") == "lock")
            let ended = try await asking.end(second)
            #expect(ended.string("status") == "stopped_by_user" && ended.string("reason") == "taken_over", "\(ended)")
            #expect(try await asking.allow(second) == 409)
            #expect(asking.opens.value == 1 && rig.executor.gate.current == .taken)
        }
    }

    @Test(.timeLimit(.minutes(1))) func allowWhileNobodyIsThereOrOnAPasswordRunsNothingAndSaysWhy() async throws {
        for (why, reason) in [("lock", "screen_locked"), ("sleep", "screen_locked"), ("password", "secure_input")] {
            let rig = try await Rig()
            defer { rig.hub.stop() }
            let asking = try await Asking(rig)
            defer { asking.listening.cancel() }
            let secure = Lock()
            rig.executor.secureInputProvider = { (secure.on, nil) }
            let first = try await asking.plan("first")
            rig.screen.on = why == "lock"
            rig.executor.asleep.value = why == "sleep" ? 1 : 0
            secure.on = why == "password"
            #expect(try await asking.allow(first) == 200)
            let ended = try await asking.end(first)
            #expect(ended.string("status") == "denied" && ended.string("reason") == reason, "\(ended)")
            #expect(!ended.string("context").isEmpty)
            #expect(asking.opens.value == 0)
            #expect(try await rig.hold().string("reason") == why)
        }
    }

    /// The bar's own buttons, pressed in an app that may press Resume.
    @Test(.timeLimit(.minutes(1))) func theBarsPauseAndEndCanBePressedFromAnAppOfTheirs() async throws {
        let rig = try await Rig()
        defer { rig.hub.stop() }
        func press(_ button: String, _ scopes: [HubScope] = [.handsDecide]) async throws -> (status: Int, body: JSONObject) {
            try await rig.post("session/press", ["button": button], scopes: scopes)
        }
        // Nothing moves the Mac yet, so there is nothing to pause. An agent's pass presses neither.
        #expect(try await press("pause").body.string("error") == "not_pressed")
        #expect(try await press("pause", [.handsRead, .handsRun]).status == 403)
        #expect(try await press("end", [.handsRead, .handsRun]).status == 403)
        #expect(try await rig.plan("first").status == 200)
        let paused = try await press("pause")
        #expect(paused.status == 200, "\(paused)")
        let hold = try await rig.hold()
        #expect(hold.string("reason") == "pill")
        #expect(try await rig.plan("held").body.string("error") == "paused_by_user")
        #expect(try await rig.resume(hold.string("id")).status == 200)
        #expect(try await rig.plan("again").status == 200)
        // End stops what runs, and nothing starts again by itself.
        async let running = rig.plan("long", ms: 5_000)
        try await until("running") { rig.executor.gate.isRunning }
        #expect(try await press("end").status == 200)
        // Whoever waits on the plan may hear "stopping" first.
        var long = try await running.body
        for _ in 0..<400 where ["running", "stopping"].contains(long.string("status")) {
            try await Task.sleep(for: .milliseconds(15))
            long = try await rig.read(long)
        }
        #expect(long.string("status") == "stopped_by_user", "\(long)")
        try await until("free") { rig.executor.gate.current == .idle }
        #expect(try await rig.plan("after").body.string("error") == "session_ended")
    }

    @Test(.timeLimit(.minutes(1))) func aPauseFromAnAppNeedsAResumeThereAndAnEndHoldsAtOnce() async throws {
        let rig = try await Rig(clients: "mcp")
        defer { rig.hub.stop() }
        #expect(try await rig.plan("first").status == 200)
        #expect(try await rig.post("session/press", ["button": "pause"], scopes: [.handsDecide]).body.string("error") == "not_pressed")
        #expect(try await rig.plan("second").status == 200)
        // With nothing left on the bar too, the answer comes only once new work is held.
        for _ in 0..<2 {
            #expect(try await rig.post("session/press", ["button": "end"], scopes: [.handsDecide]).status == 200)
            #expect(try await rig.plan("after").body.string("error") == "session_ended")
        }
    }

    @Test(.timeLimit(.minutes(1))) func aPasswordFieldFoundBeforeTheRunHandsTheMacOver() async throws {
        let rig = try await Rig()
        defer { rig.hub.stop() }
        rig.executor.receive(["id": "c", "kind": "session", "op": "hand_over"])
        #expect(try await rig.hold().string("reason") == "password")
        #expect(try await rig.plan("next").body.string("error") == "paused_by_user")
        // Hands off ends it for the hub too, even when the Mac is gone before it can say so.
        try rig.hub.policy(["enabled": false])
        rig.hub.hands.attach(nil)
        #expect(try await rig.hub.inbox.call("v1/hands/status")["enabled"] as? Bool == false)
        rig.executor.endSoon(by: .handsOff)
        try await until("ended") { rig.executor.gate.current == .idle }
        try rig.hub.policy(["enabled": true])
        rig.hub.hands.attach(rig.executor)
        #expect(try await rig.plan("again").body.string("status") == "done")
    }

    @Test(.timeLimit(.minutes(1))) func aPasswordFieldIsTheSameTakeover() async throws {
        let rig = try await Rig()
        defer { rig.hub.stop() }
        let secure = Lock()
        rig.executor.secureInputProvider = { (secure.on, nil) }
        // A password box is there once Finder opens. The shortcut after it reaches the password check and is never sent.
        let app = HandsApps.Found(url: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"), bundle: "com.apple.finder", name: "Finder")
        rig.executor.opener = HandsOpener(find: { _ in app }, app: { _ in secure.on = true; return .success([99999]) }, url: { _ in .failure(.init(code: "live_input_off")) },
                                          reopen: { _ in .failure(.init(code: "live_input_off")) }, running: { _ in true })
        let plan: JSONObject = ["intent": "Open", "target": "mac", "request_id": "open", "finish": "none",
                                "steps": [["do": "open", "app": "Finder"], ["do": "key", "key": "Meta+n"]]]
        let stopped = try await rig.post("plans?wait=1", plan)
        #expect(stopped.body.string("reason") == "secure_input", "\(stopped)")
        #expect(try await rig.hold().string("reason") == "password")
        // Leaving the password field is not a Resume.
        secure.on = false
        #expect(!rig.executor.clearSecureInputHandbackIfInactive())
        #expect(try await rig.plan("next").body.string("error") == "paused_by_user")
    }

    @Test(.timeLimit(.minutes(1))) func lateReportsNeverTakeYourTurnOffTheBar() {
        var machine = HandsSessionMachine()
        machine.apply(.takenOver(HandsMacExecutor.yours, byYou: true), now: 0)
        #expect(machine.state == .paused && machine.snapshot.handbackKind == .takenOver)
        machine.apply(.acting(HandsActing(intent: "Write", step: "Type"), agent: nil), now: 1)
        machine.apply(.planEnded(status: "done", text: "Finished", handback: false), now: 2)
        machine.apply(.touch(agent: "claude-code"), now: 3)
        #expect(machine.state == .paused && machine.snapshot.detail == "You have control. Resume when you are ready.")
        machine.apply(.resumed, now: 4)
        #expect(machine.state == .thinking && machine.snapshot.handbackKind == nil)
    }

    @Test(.timeLimit(.minutes(1))) func withoutDriverOnlyATouchStillOnlyPauses() async throws {
        let rig = try await Rig(clients: "mcp")
        defer { rig.hub.stop() }
        async let running = rig.plan("ordinary", ms: 1500)
        try await until("running") { rig.executor.gate.isRunning }
        rig.executor.gate.observe(type: .leftMouseDown, event: click())
        #expect(rig.executor.gate.current == .pausedByYou && !rig.executor.gate.take(.lock))
        rig.executor.resumePressed()
        #expect(try await running.body.string("status") == "done")
        #expect(rig.executor.gate.current == .idle && !FileManager.default.fileExists(atPath: rig.file.path))
    }
}
