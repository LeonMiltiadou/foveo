import AppKit

// MARK: What the bar shows

// The session bar's states are the schema's `SessionState` (HandsGenerated.swift). One session runs from an
// agent's first call until the person ends it, the agent ends it, or it sits idle too long.

enum HandsSessionEndedBy: String, Equatable {
    case person, agent, idle, handsOff = "hands_off"
}

/// A step under way: what it does, how far the plan is, and the control it is about to use.
struct HandsActing: Equatable {
    var intent: String
    /// "Filling "Name"".
    var step: String
    /// "3/7".
    var progress: String?
    /// In Cocoa screen coordinates, for the brackets.
    var target: CGRect?
    var ripple = false
    /// "Foveo is using the pointer".
    var note: String?
}

/// A question the bar asks the person before a step runs.
struct HandsAsking: Equatable {
    var intent: String
    /// "press "Send" in Mail".
    var what: String
    var why: String
    /// "Heads-up: steps 2–4 couldn't be confirmed".
    var headsUp: String?
    /// Foveo closed an open menu to ask, and says so.
    var menuClosed = false
    var progress: String?
    var target: CGRect?
    /// When the question times out (the plan stops): the ring shows only in its last minute.
    var deadline: Date
}

/// What the executor tells the session. Posted to the main thread; the machine decides what the bar shows.
enum HandsSessionFact: Equatable {
    /// An agent called (hands_status, a preview): a session starts, or carries on.
    case touch(agent: String?)
    case looking(app: String, planning: Bool, agent: String?)
    case lookDone
    case acting(HandsActing, agent: String?)
    case asking(HandsAsking)
    case paused(byYou: Bool)
    case resumed
    /// A plan finished. `handback`: the person has to do something (a password) before the agent carries on.
    case planEnded(status: String, text: String, handback: Bool)
    case backTo(String?)
    case end(by: HandsSessionEndedBy)
    /// Agent windows Foveo tucked away right now.
    case tucked(Int)
    /// A window the agent needs is on another Space, and macOS kept it there: the person can switch.
    case otherSpace(app: String?)
    /// The person's "Pause new plans" in the bar: the next plan starts paused.
    case holdNewPlans(Bool)
    /// The pointer is over the idle dot.
    case hover(Bool)
    /// Hands was turned on again: the person's own yes, so their End no longer holds.
    case handsOn
}

/// Everything the bar draws, and nothing else.
struct HandsSessionSnapshot: Equatable {
    var state: HandsSessionState = .off
    /// Who is working: the MCP client's name, "Your agent" when it gave none.
    var agent = HandsSessionMachine.defaultAgent
    /// When the session started and when this state began (wall clock, for the elapsed time only).
    var startedAt: Date?
    var since = Date.distantPast
    var app = ""
    var planning = false
    var acting: HandsActing?
    var asking: HandsAsking?
    var pausedByYou = true
    var handback = false
    /// A line under the title: how the last plan ended, or why the bar is paused.
    var detail: String?
    var holdNewPlans = false
    var tucked = 0
    var otherSpace: String?
    var backTo: String?
    var endedBy: HandsSessionEndedBy?
    /// The idle dot opened under the pointer.
    var expanded = false

    var title: String {
        switch state {
        case .off: ""
        case .looking: planning ? "Planning in \(app)" : "Looking at \(app)"
        case .thinking, .idle: "\(agent) is working with Foveo"
        case .acting: [acting?.step ?? "Working", acting?.progress].compactMap { $0 }.joined(separator: " · ")
        case .asking: asking.map { "About to \($0.what)" } ?? "Allow this step?"
        case .paused: handback ? "Your turn" : (pausedByYou ? "Paused · you have control" : "Paused by your agent")
        case .ended: "Session ended"
        }
    }
}

// MARK: The machine

/// The bar's state machine, without a window or a timer: facts in, a snapshot out, and `tick` for time.
/// Times are seconds on a monotonic clock, so a wall clock change never strands the bar.
struct HandsSessionMachine: Equatable {
    static let defaultAgent = "Your agent"
    /// "Looking at TextEdit" stays up at least this long, so it never flickers.
    static let lookHold: TimeInterval = 0.6
    /// Thinking this long with nothing new: the bar shrinks to a dot.
    static let idleAfter: TimeInterval = 90
    /// "Session ended" shows this long, then the bar goes.
    static let endedFor: TimeInterval = 1.2
    /// After the person ends a session, agents' calls wake nothing for this long (the hubs refuse their work).
    static let cooldown: TimeInterval = 120
    /// Elapsed time shows in the thinking bar after this long.
    static let elapsedAfter: TimeInterval = 5

    static var uptime: TimeInterval { TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }

    private(set) var snapshot = HandsSessionSnapshot()
    /// When the current state began.
    private(set) var stateSince: TimeInterval = 0
    /// The last thing an agent did, for idle and idle end.
    private(set) var lastActivity: TimeInterval = 0
    private var lookingSince: TimeInterval?
    /// A look finished inside its hold: thinking once the hold is over.
    private var lookDone = false
    private(set) var cooldownUntil: TimeInterval = 0

    var state: HandsSessionState { snapshot.state }
    var inCooldown: Bool { cooldownUntil > 0 }

    /// The MCP client's name, as the bar says it: "claude-code" is "Claude Code".
    static func agentName(_ raw: String?) -> String? {
        guard var name = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        let known: [String: String] = [
            "claude-code": "Claude Code", "claude-ai": "Claude", "claude": "Claude", "cursor": "Cursor", "cursor-vscode": "Cursor",
            "codex": "Codex", "codex-mcp-client": "Codex", "visual studio code": "VS Code", "vscode": "VS Code", "gemini-cli": "Gemini",
            "windsurf": "Windsurf", "antigravity": "Antigravity", "pi": "Pi",
        ]
        if let found = known[name.lowercased()] { return found }
        for suffix in ["-mcp-client", "-mcp", " mcp client"] where name.lowercased().hasSuffix(suffix) { name = String(name.dropLast(suffix.count)) }
        if name == name.lowercased(), !name.contains(" ") {
            name = name.split(whereSeparator: { $0 == "-" || $0 == "_" }).map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        }
        return String(name.prefix(40))
    }

    private mutating func move(_ state: HandsSessionState, now: TimeInterval, wall: Date) {
        if snapshot.state != state {
            snapshot.state = state
            stateSince = now
            snapshot.since = wall
        }
        if state != .idle { snapshot.expanded = false }
        if state != .acting { snapshot.acting = nil }
        if state != .asking { snapshot.asking = nil }
        if state != .looking { lookingSince = nil; lookDone = false }
        if state != .paused { snapshot.handback = false }
    }

    /// A session starts (or carries on): nothing comes back during the person's cooldown.
    private mutating func wake(agent: String?, now: TimeInterval, wall: Date) -> Bool {
        if inCooldown { return false }
        if let name = Self.agentName(agent) { snapshot.agent = name }
        if snapshot.state == .off || snapshot.state == .ended {
            snapshot = HandsSessionSnapshot(agent: snapshot.agent, startedAt: wall, holdNewPlans: false)
            stateSince = now
            snapshot.since = wall
        }
        lastActivity = now
        return true
    }

    mutating func apply(_ fact: HandsSessionFact, now: TimeInterval, wall: Date = Date()) {
        switch fact {
        case .touch(let agent):
            guard wake(agent: agent, now: now, wall: wall) else { return }
            if [.off, .idle, .ended].contains(snapshot.state) { move(.thinking, now: now, wall: wall) }
        case .looking(let app, let planning, let agent):
            guard wake(agent: agent, now: now, wall: wall) else { return }
            // A look while a plan acts or asks (a second agent call) never hides what the plan is doing.
            guard [.off, .thinking, .idle, .looking].contains(snapshot.state) else { return }
            move(.looking, now: now, wall: wall)
            snapshot.app = app.isEmpty ? "this Mac" : app
            snapshot.planning = planning
            lookingSince = now
            lookDone = false
        case .lookDone:
            guard snapshot.state == .looking, let since = lookingSince else { return }
            lastActivity = now
            if now - since >= Self.lookHold { move(.thinking, now: now, wall: wall) } else { lookDone = true }
        case .acting(let acting, let agent):
            guard wake(agent: agent, now: now, wall: wall) else { return }
            move(.acting, now: now, wall: wall)
            snapshot.acting = acting
            snapshot.otherSpace = nil
        case .asking(let asking):
            guard wake(agent: nil, now: now, wall: wall) else { return }
            move(.asking, now: now, wall: wall)
            snapshot.asking = asking
        case .paused(let byYou):
            guard snapshot.state != .off, snapshot.state != .ended else { return }
            lastActivity = now
            move(.paused, now: now, wall: wall)
            snapshot.pausedByYou = byYou
            snapshot.handback = false
            snapshot.detail = byYou ? "Resume when you are ready." : "Resume to let it carry on."
        case .resumed:
            guard snapshot.state == .paused else { return }
            lastActivity = now
            // A handback is over once the person says so; a paused plan carries on with its next step.
            let handback = snapshot.handback
            move(.thinking, now: now, wall: wall)
            snapshot.detail = handback ? nil : "Carrying on…"
            snapshot.holdNewPlans = false
        case .planEnded(let status, let text, let handback):
            guard snapshot.state != .off, snapshot.state != .ended else { return }
            lastActivity = now
            if handback {
                move(.paused, now: now, wall: wall)
                snapshot.handback = true
                snapshot.pausedByYou = true
                snapshot.detail = text.isEmpty ? "Foveo does not type passwords." : text
            } else {
                move(.thinking, now: now, wall: wall)
                snapshot.detail = text.isEmpty ? (status == "done" ? nil : "Stopped") : text
            }
        case .backTo(let app):
            snapshot.backTo = app
        case .end(let by):
            if by == .person || by == .handsOff { cooldownUntil = now + Self.cooldown }
            guard snapshot.state != .off, snapshot.state != .ended else { return }
            move(.ended, now: now, wall: wall)
            snapshot.endedBy = by
            snapshot.detail = nil
            snapshot.otherSpace = nil
            snapshot.backTo = nil
            snapshot.holdNewPlans = false
        case .tucked(let count):
            snapshot.tucked = max(0, count)
        case .otherSpace(let app):
            snapshot.otherSpace = app
        case .handsOn:
            cooldownUntil = 0
        case .holdNewPlans(let on):
            snapshot.holdNewPlans = on
        case .hover(let on):
            if snapshot.state == .idle { snapshot.expanded = on }
        }
    }

    /// Moves on with time: a finished look gives way, a quiet session shrinks and then ends, "Session ended"
    /// goes, and the person's cooldown runs out.
    mutating func tick(now: TimeInterval, idleEndMinutes: Int, wall: Date = Date()) {
        if cooldownUntil > 0, now >= cooldownUntil { cooldownUntil = 0 }
        switch snapshot.state {
        case .looking:
            if lookDone, let since = lookingSince, now - since >= Self.lookHold { move(.thinking, now: now, wall: wall) }
        case .thinking, .idle:
            if idleEndMinutes > 0, now - lastActivity >= TimeInterval(idleEndMinutes) * 60 {
                apply(.end(by: .idle), now: now, wall: wall)
            } else if snapshot.state == .thinking, now - lastActivity >= Self.idleAfter {
                move(.idle, now: now, wall: wall)
            }
        case .ended:
            if now - stateSince >= Self.endedFor {
                let agent = snapshot.agent
                snapshot = HandsSessionSnapshot(agent: agent)
                stateSince = now
            }
        default: break
        }
    }

    /// The next time `tick` has something to do, if any.
    func nextDeadline(idleEndMinutes: Int) -> TimeInterval? {
        var times = [TimeInterval]()
        if cooldownUntil > 0 { times.append(cooldownUntil) }
        switch snapshot.state {
        case .looking: if lookDone, let since = lookingSince { times.append(since + Self.lookHold) }
        case .thinking:
            times.append(lastActivity + Self.idleAfter)
            if idleEndMinutes > 0 { times.append(lastActivity + TimeInterval(idleEndMinutes) * 60) }
        case .idle: if idleEndMinutes > 0 { times.append(lastActivity + TimeInterval(idleEndMinutes) * 60) }
        case .ended: times.append(stateSince + Self.endedFor)
        default: break
        }
        return times.min()
    }
}

// MARK: Where the bar sits

/// Where the bar goes on a display so it never covers what a pointer step is about to touch. Pure: the
/// display, the bar's size, the areas to keep clear and where it is now, in top-left global points.
enum HandsPillPlacement {
    enum Corner: Equatable { case topLeft, topRight, bottomLeft, bottomRight }
    enum Anchor: Equatable { case topCenter, bottomCenter, topRight, topLeft, bottomRight, bottomLeft, dot(Corner) }

    static let order: [Anchor] = [.topCenter, .bottomCenter, .topRight, .topLeft, .bottomRight, .bottomLeft]
    static let margin: CGFloat = 8
    static let dot: CGFloat = 28

    /// The bar's frame for an anchor, inside the display's visible frame (8 pt margin). `size` is what the bar
    /// measures in that form (a dot is small).
    static func frame(_ anchor: Anchor, screen: CGRect, size: CGSize) -> CGRect {
        let inner = screen.insetBy(dx: margin, dy: margin)
        let left = inner.minX, right = inner.maxX - size.width, center = inner.midX - size.width / 2
        let top = inner.minY, bottom = inner.maxY - size.height
        switch anchor {
        case .topCenter: return CGRect(x: center, y: top, width: size.width, height: size.height)
        case .bottomCenter: return CGRect(x: center, y: bottom, width: size.width, height: size.height)
        case .topRight, .dot(.topRight): return CGRect(x: right, y: top, width: size.width, height: size.height)
        case .topLeft, .dot(.topLeft): return CGRect(x: left, y: top, width: size.width, height: size.height)
        case .bottomRight, .dot(.bottomRight): return CGRect(x: right, y: bottom, width: size.width, height: size.height)
        case .bottomLeft, .dot(.bottomLeft): return CGRect(x: left, y: bottom, width: size.width, height: size.height)
        }
    }

    /// The areas a pointer step needs clear: the target with 24 pt around it, the pointer's path with 32 pt, and the
    /// window's top band when the target sits in its top 64 pt (a bar over a title bar hides tabs and toolbars).
    static func keepOut(target: CGRect?, path: [CGPoint], window: CGRect?) -> [CGRect] {
        var out = [CGRect]()
        if let target, !target.isNull { out.append(target.insetBy(dx: -24, dy: -24)) }
        if !path.isEmpty {
            let box = path.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
            out.append(box.insetBy(dx: -32, dy: -32))
        }
        if let window, let target, target.minY - window.minY < 64 {
            out.append(CGRect(x: window.minX, y: window.minY, width: window.width, height: 64))
        }
        return out
    }

    /// Stays put while clear; otherwise the first clear place in order; and when nothing is clear, a dot in the
    /// farthest clear corner from what must stay clear (the farthest corner when none is clear).
    static func choose(screen: CGRect, size: CGSize, keepOut: [CGRect], current: Anchor?) -> Anchor {
        func clear(_ anchor: Anchor) -> Bool {
            let frame = frame(anchor, screen: screen, size: anchor.isDot ? CGSize(width: dot, height: dot) : size)
            return !keepOut.contains { $0.intersects(frame) }
        }
        if let current, !current.isDot, clear(current) { return current }
        if let found = order.first(where: clear) { return found }
        // The middle of what must stay clear: the average of the areas' centres.
        let middle = keepOut.isEmpty ? CGPoint(x: screen.midX, y: screen.midY)
            : CGPoint(x: keepOut.map(\.midX).reduce(0, +) / CGFloat(keepOut.count), y: keepOut.map(\.midY).reduce(0, +) / CGFloat(keepOut.count))
        let corners: [(Corner, CGPoint)] = [(.topLeft, CGPoint(x: screen.minX, y: screen.minY)), (.topRight, CGPoint(x: screen.maxX, y: screen.minY)),
                                            (.bottomLeft, CGPoint(x: screen.minX, y: screen.maxY)), (.bottomRight, CGPoint(x: screen.maxX, y: screen.maxY))]
        let byDistance = corners.sorted { hypot($0.1.x - middle.x, $0.1.y - middle.y) > hypot($1.1.x - middle.x, $1.1.y - middle.y) }
        return byDistance.map { Anchor.dot($0.0) }.first(where: clear) ?? .dot(byDistance[0].0)
    }
}

extension HandsPillPlacement.Anchor {
    var isDot: Bool { if case .dot = self { return true } else { return false } }
}

// MARK: The session

/// Draws the session: the bar and the brackets. `HandsHUD` in the app; a recorder in tests.
@MainActor
protocol HandsSessionPresenting: AnyObject {
    func render(_ snapshot: HandsSessionSnapshot)
    /// Moves the bar out of the way of what a pointer step will touch (top-left global points), and says where
    /// it ends up. Synchronous: the caller checks the path against the new frame.
    func dodge(_ keepOut: [CGRect]) -> CGRect?
    /// The bar's frame in global display points (top-left origin), so clicks on it are not a takeover.
    var pillFrame: CGRect? { get }
}

/// The one source of truth for the session bar. The executor reports facts; the machine decides; the presenter
/// draws `snapshot`. Main thread only.
@MainActor
final class HandsSession {
    private(set) var machine = HandsSessionMachine()
    var snapshot: HandsSessionSnapshot { machine.snapshot }
    weak var presenter: HandsSessionPresenting?
    /// `session.state` events for the hub, on each change of state.
    var emit: (JSONObject) -> Void = { _ in }
    /// The session ended itself (idle): the executor tidies up.
    var onIdleEnd: () -> Void = {}
    /// Minutes of quiet before a session ends on its own (0: never), from Settings.
    var idleEndMinutes: () -> Int = { 10 }
    var clock: () -> TimeInterval = { HandsSessionMachine.uptime }
    private var timer: DispatchWorkItem?

    func report(_ fact: HandsSessionFact) {
        let before = machine
        machine.apply(fact, now: clock())
        changed(from: before)
    }

    func tick() {
        let before = machine
        machine.tick(now: clock(), idleEndMinutes: idleEndMinutes())
        changed(from: before)
    }

    var pillFrame: CGRect? { presenter?.pillFrame }

    /// Before a pointer step: the bar moves clear of it and the caller learns where it went.
    func clearPath(_ keepOut: [CGRect]) -> CGRect? { presenter?.dodge(keepOut) }

    private func changed(from before: HandsSessionMachine) {
        if before.snapshot != machine.snapshot { presenter?.render(machine.snapshot) }
        let now = machine.snapshot
        if before.snapshot.state != now.state {
            var event: JSONObject = ["kind": "session.state", "state": now.state.rawValue]
            if let started = now.startedAt, now.state != .off { event["started_at"] = HandsClock.now(started) }
            if now.state == .ended, let by = now.endedBy { event["by"] = by.rawValue }
            emit(event)
            if now.state == .ended, now.endedBy == .idle { onIdleEnd() }
        }
        schedule()
    }

    private func schedule() {
        timer?.cancel()
        timer = nil
        guard let at = machine.nextDeadline(idleEndMinutes: idleEndMinutes()) else { return }
        let work = DispatchWorkItem { [weak self] in self?.tick() }
        timer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.01, at - clock() + 0.01), execute: work)
    }
}
