import AppKit
import Testing
@testable import FoveoKit

/// The flow of a plan on the Mac as a person and an agent feel it: answering the pill is never a takeover
/// and never asked twice, sheets are part of their window, and Fast in Settings means fast. Everything here
/// is silent: no window, no pointer moves, no capture (events are built and classified, never posted). The
/// same sheet and ref paths on a real window run in the lab host
/// (`HandsTests.macHandsReliabilityOnARealWindow`, on CI or with FOVEO_VISIBLE_TESTS=1).
@MainActor
struct HandsFlowTests {
    init() { Outside.makeInert() }

    // MARK: Answering the pill is not taking over

    /// A real hand's pointer move this far from where the gate anchored it: well past the takeover threshold.
    private func move(from gate: HandsGate, by offset: CGFloat = 200) -> CGEvent {
        let here = CGPoint(x: gate.anchorX.double + offset, y: gate.anchorY.double + offset)
        let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: here, mouseButton: .left)!
        event.setDoubleValueField(.mouseEventDeltaX, value: Double(offset))
        event.setDoubleValueField(.mouseEventDeltaY, value: Double(offset))
        return event
    }

    @Test func movingOffThePillAfterAnAnswerIsNotATakeover() {
        let gate = HandsGate()
        gate.begin()
        gate.ask()
        gate.answered()
        // The person clicked Allow and moves the pointer back to their work: the plan carries on.
        #expect(gate.observe(type: .mouseMoved, event: move(from: gate)) == .ignored)
        #expect(gate.isRunning)
        // Once the moment has passed, moving the pointer is taking over again, at once.
        let later = HandsClockNs.now() + HandsGate.pillGraceNs + 1_000_000
        #expect(gate.observe(type: .mouseMoved, event: move(from: gate), now: later) == .paused(.pointer))
    }

    @Test func resumingFromThePillIsNotATakeoverEither() {
        let gate = HandsGate()
        gate.begin()
        #expect(gate.pauseByYou(.click))
        #expect(gate.resume())
        #expect(gate.observe(type: .mouseMoved, event: move(from: gate)) == .ignored)
        #expect(gate.isRunning)
    }

    @Test func clicksAndKeysStillTakeOverInstantlyRightAfterAnAnswer() {
        let gate = HandsGate()
        gate.begin()
        gate.ask()
        gate.answered()
        let away = CGPoint(x: gate.anchorX.double + 300, y: gate.anchorY.double + 300)
        let click = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: away, mouseButton: .left)!
        #expect(gate.observe(type: .leftMouseDown, event: click) == .paused(.click))
        let other = HandsGate()
        other.begin()
        other.ask()
        other.answered()
        let key = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
        #expect(other.observe(type: .keyDown, event: key) == .paused(.key))
    }

    @Test func thePointerOverThePillIsNeverATakeover() {
        let gate = HandsGate()
        gate.begin()
        let pill = CGRect(x: gate.anchorX.double + 150, y: gate.anchorY.double + 150, width: 300, height: 120)
        gate.setPill(pill)
        let onPill = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: pill.midX, y: pill.midY),
                             mouseButton: .left)!
        let later = HandsClockNs.now() + HandsGate.pillGraceNs + 1_000_000
        #expect(gate.observe(type: .mouseMoved, event: onPill, now: later) == .ignored)
        #expect(gate.isRunning)
    }

    /// Wait until the sink has seen `count` events of a kind.
    private func waitFor(_ sink: HandsLabHarness.Sink, _ kind: String, count: Int = 1) async throws {
        let until = Date().addingTimeInterval(10)
        while sink.kinds.filter({ $0 == kind }).count < count, Date() < until { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(sink.kinds.filter { $0 == kind }.count >= count, "\(kind): \(sink.kinds)")
    }

    @Test(.timeLimit(.minutes(1))) func allowThenMovingAwayRunsTheStepWithoutATakeover() async throws {
        let executor = HandsMacExecutor(liveInput: false)
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        sink.onEvent = Self.pillDecides(executor, "p_allow")
        executor.receive(Self.plan("p_allow", [["do": "wait", "ms": 400]], ask: [1]))
        try await waitFor(sink, "step.asking")
        executor.answerPressed("allow")
        try await waitFor(sink, "step.started")
        // The click on Allow is done; the pointer leaves the pill while the step runs.
        executor.gate.observe(type: .mouseMoved, event: move(from: executor.gate))
        let result = try await sink.next()
        #expect(result.string("status") == "done", "\(result)")
        #expect((result["steps"] as? [JSONObject])?.first?.string("status") == "ok", "\(result)")
        #expect(!sink.kinds.contains("human.took_over"), "\(sink.kinds)")
        #expect(sink.kinds.filter { $0 == "step.asking" }.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aStepAllowedOnceIsNeverAskedAgainAfterAPause() async throws {
        let executor = HandsMacExecutor(liveInput: false)
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        let asks = HandsAtomic(0)
        // Allow, and a takeover that lands before the step starts (the gate is still asking).
        let decides = Self.pillDecides(executor, "p_once")
        sink.onEvent = { event in
            decides(event)
            guard event.string("kind") == "step.asking" else { return }
            executor.answerPressed("allow")
            if asks.exchange(asks.value + 1) == 0 { executor.gate.pauseByYou(.click) }
        }
        executor.receive(Self.plan("p_once", [["do": "wait", "ms": 1], ["do": "wait", "ms": 1]], ask: [1]))
        try await waitFor(sink, "human.took_over")
        executor.resumePressed()
        let result = try await sink.next()
        #expect(result.string("status") == "done", "\(result)")
        #expect((result["steps"] as? [JSONObject])?.map { $0.string("status") } == ["ok", "ok"], "\(result)")
        #expect(asks.value == 1, "asked \(asks.value) times: \(sink.kinds)")
    }

    @Test(.timeLimit(.minutes(1))) func aDeciderAllowIsNotAskedForAgainAfterAPause() async throws {
        let executor = HandsMacExecutor(liveInput: false)
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        let requests = HandsAtomic(0)
        // The decider allows, and a takeover lands before the step starts.
        sink.onEvent = { event in
            guard event.string("kind") == "decision.request" else { return }
            executor.receive(["kind": "decide", "plan_id": "p_decider", "step": 1, "decision": "allow"])
            if requests.exchange(requests.value + 1) == 0 { executor.gate.pauseByYou(.click) }
        }
        executor.receive(Self.plan("p_decider", [["do": "wait", "ms": 1]], ask: [1]))
        try await waitFor(sink, "human.took_over")
        executor.resumePressed()
        let result = try await sink.next()
        #expect(result.string("status") == "done", "\(result)")
        #expect(requests.value == 1)
    }

    @Test func anApprovalCoversOneActionOnly() {
        let save = HandsMacExecutor.approvalKey(what: "press \"Delete\" in TextEdit", why: "Deleting asks first.", fingerprint: "AXButton|||Delete", window: 7)
        #expect(save == HandsMacExecutor.approvalKey(what: "press \"Delete\" in TextEdit", why: "Deleting asks first.", fingerprint: "AXButton|||Delete", window: 7))
        // The same step resolving to another control, or in another window, is a new question.
        #expect(save != HandsMacExecutor.approvalKey(what: "press \"Delete\" in TextEdit", why: "Deleting asks first.", fingerprint: "AXButton||trash|Delete", window: 7))
        #expect(save != HandsMacExecutor.approvalKey(what: "press \"Delete\" in TextEdit", why: "Deleting asks first.", fingerprint: "AXButton|||Delete", window: 8))
        #expect(save != HandsMacExecutor.approvalKey(what: "press \"Delete All\" in TextEdit", why: "Deleting asks first.", fingerprint: "AXButton|||Delete", window: 7))
    }

    // MARK: Sheets are part of their window

    @Test func sheetsAreNeverOfferedAsWindows() {
        let document = HandsWindows.Info(id: 1, pid: 8, app: "TextEdit", title: "Untitled", bounds: CGRect(x: 0, y: 0, width: 600, height: 400))
        let save = HandsWindows.Info(id: 2, pid: 8, app: "TextEdit", title: "Save", bounds: CGRect(x: 20, y: 20, width: 500, height: 300))
        let kinds: [CGWindowID: HandsWindows.Kind] = [1: .document, 2: .sheet]
        #expect(HandsWindows.documents([document, save], kinds: kinds).map(\.id) == [1])
        // Even an app whose only other window is a sheet never offers the sheet on its own.
        #expect(HandsWindows.documents([save], kinds: [2: .sheet]).isEmpty)
    }

    @Test func aSheetsWindowIsFoundWhereTheSheetIs() {
        func row(_ id: Int, pid: Int = 8, _ bounds: CGRect, layer: Int = 0) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer,
             kCGWindowBounds as String: bounds.dictionaryRepresentation as NSDictionary]
        }
        let document = CGRect(x: 100, y: 100, width: 600, height: 400)
        let sheet = CGRect(x: 150, y: 128, width: 500, height: 300)
        let rows = [row(1, document), row(2, sheet), row(3, pid: 9, sheet), row(4, sheet, layer: 3)]
        // The unlisted window of the same app at the sheet's frame; never the document, another app or a menu.
        #expect(HandsWindows.sheetWindow(at: sheet, pid: 8, rows: rows, listed: [1]) == 2)
        // A sheet window whose bounds differ a little (a shadow, an animation) still holds the sheet's middle.
        let shifted = [row(1, document), row(2, sheet.insetBy(dx: -12, dy: -6))]
        #expect(HandsWindows.sheetWindow(at: sheet, pid: 8, rows: shifted, listed: [1]) == 2)
        // Nothing unlisted there: no sheet window, rather than the document behind.
        #expect(HandsWindows.sheetWindow(at: sheet, pid: 8, rows: [row(1, document)], listed: [1]) == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [nil, "calm", "fast"] as [String?])
    func shortPlansUseOneTimingEvenWithLegacyPreferences(legacy: String?) async throws {
        let executor = HandsMacExecutor(liveInput: false)
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        let steps = Array(repeating: ["do": "wait", "ms": 1] as JSONObject, count: 15)
        var command = Self.plan("p_fast", steps)
        var input: JSONObject = ["intent": "Carry on", "target": "mac", "finish": "none", "steps": steps]
        input["pace"] = legacy
        command["plan"] = try HandsValidator.object("RunInput", input)
        let started = Date()
        executor.receive(command)
        let result = try await sink.next()
        let elapsed = Date().timeIntervalSince(started)
        #expect(result.string("status") == "done", "\(result)")
        // The old delay took 4.8 seconds in pauses alone. Allow for a busy CI runner.
        #expect(elapsed < 3, "15 fast steps took \(elapsed)s")
    }

    @Test(.timeLimit(.minutes(1))) func expiredApprovalRejectsLateAllowAndReleasesTheNextPlan() async throws {
        let executor = HandsMacExecutor(liveInput: false)
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        sink.onEvent = Self.pillDecides(executor, "p_expired")
        var command = Self.plan("p_expired", [["do": "wait", "ms": 1]], ask: [1])
        command["decision_timeout_ms"] = 1000
        executor.receive(command)
        try await waitFor(sink, "step.asking")
        try await Task.sleep(nanoseconds: 1_200_000_000)
        executor.answerPressed("allow")
        let result = try await sink.next()
        #expect(result.string("status") == "denied" && result.string("reason") == "timeout", "\(result)")
        #expect(!sink.kinds.contains("step.started"))
        #expect(sink.kinds.contains("step.answered"))
        executor.receive(Self.plan("p_after", [["do": "wait", "ms": 1]]))
        let after = try await sink.next()
        #expect(after.string("status") == "done")
    }

    @Test(.timeLimit(.minutes(1))) func handoffKeepsTheOriginalDeadlineAndIgnoresAnUnrelatedAnswer() async throws {
        let executor = HandsMacExecutor(liveInput: false)
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        sink.onEvent = { event in
            guard event.string("kind") == "decision.request" else { return }
            executor.receive(["kind": "decide", "plan_id": "p_bound", "step": 1, "question_id": "older", "decision": "allow"])
            Self.pillDecides(executor, "p_bound")(event)
        }
        var pending = Self.plan("p_bound", [["do": "wait", "ms": 1]], ask: [1])
        pending["decision_timeout_ms"] = 15_000
        pending["decision_deadline_ms"] = Int(Date().addingTimeInterval(1).timeIntervalSince1970 * 1000)
        executor.receive(pending)
        try await waitFor(sink, "step.asking")
        executor.answerPressed("allow", question: UUID())
        let result = try await sink.next(timeout: 4)
        #expect(result.string("reason") == "timeout", "\(result)")
        #expect(!sink.kinds.contains("step.started"))
    }

    // MARK: Helpers

    /// The hub's answer to a step it asked about: the person decides, in the pill.
    static func pillDecides(_ executor: HandsMacExecutor, _ plan: String) -> (JSONObject) -> Void {
        { event in
            guard event.string("kind") == "decision.request" else { return }
            var reply: JSONObject = ["kind": "decide", "plan_id": plan, "step": event["step"] as? Int ?? 0, "decision": "ask_human"]
            reply["question_id"] = event["question_id"]
            executor.receive(reply)
        }
    }

    static func plan(_ id: String, _ steps: [JSONObject], ask: [Int] = []) -> JSONObject {
        ["id": "c_\(id)", "kind": "run", "plan_id": id, "approval": "builtin", "ask": ask,
         "plan": ["target": "mac", "intent": "Carry on", "finish": "none", "steps": steps] as JSONObject]
    }
}
