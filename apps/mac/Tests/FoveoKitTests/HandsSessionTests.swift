import AppKit
import SwiftUI
import Testing
@testable import FoveoKit

/// The session bar, where it sits, and the tidy desktop: all without a window on screen or a pointer move.
@Suite struct HandsSessionTests {
    // MARK: The state machine

    private func machine(_ facts: [(TimeInterval, HandsSessionFact)]) -> HandsSessionMachine {
        var machine = HandsSessionMachine()
        for (at, fact) in facts { machine.apply(fact, now: at) }
        return machine
    }

    private static let acting = HandsActing(intent: "Sign up", step: "Filling \"Name\"", progress: "3/7")

    @Test func aSessionStartsThinkingAndNamesTheAgent() {
        var machine = HandsSessionMachine()
        #expect(machine.state == .off)
        machine.apply(.touch(agent: "claude-code"), now: 10)
        #expect(machine.state == .thinking)
        #expect(machine.snapshot.title == "Claude Code is working with Foveo")
        #expect(machine.snapshot.startedAt != nil)
        var anonymous = HandsSessionMachine()
        anonymous.apply(.touch(agent: nil), now: 0)
        #expect(anonymous.snapshot.title == "Your agent is working with Foveo")
        #expect(HandsSessionMachine.agentName("codex-mcp-client") == "Codex")
        #expect(HandsSessionMachine.agentName("my-helper") == "My Helper")
        #expect(HandsSessionMachine.agentName("  ") == nil)
    }

    @Test func lookingHoldsSixHundredMilliseconds() {
        var machine = machine([(0, .looking(app: "TextEdit", planning: false, agent: nil))])
        #expect(machine.snapshot.title == "Looking at TextEdit")
        machine.apply(.lookDone, now: 0.2)
        #expect(machine.state == .looking)
        #expect(machine.nextDeadline(idleEndMinutes: 10) == 0.6)
        machine.tick(now: 0.5, idleEndMinutes: 10)
        #expect(machine.state == .looking)
        machine.tick(now: 0.61, idleEndMinutes: 10)
        #expect(machine.state == .thinking)
        // A look that took longer than the hold gives way at once.
        var slow = self.machine([(0, .looking(app: "Safari", planning: true, agent: nil))])
        #expect(slow.snapshot.title == "Planning in Safari")
        slow.apply(.lookDone, now: 0.9)
        #expect(slow.state == .thinking)
    }

    @Test func everyTransition() {
        var machine = machine([(0, .touch(agent: nil)), (1, .acting(Self.acting, agent: nil))])
        #expect(machine.state == .acting)
        #expect(machine.snapshot.title == "Filling \"Name\" · 3/7")
        let deadline = Date().addingTimeInterval(540)
        machine.apply(.asking(HandsAsking(intent: "Sign up", what: "press \"Send\" in Mail", why: "Sending asks first.", deadline: deadline)), now: 2)
        #expect(machine.state == .asking && machine.snapshot.acting == nil)
        #expect(machine.snapshot.title == "About to press \"Send\" in Mail")
        machine.apply(.paused(byYou: true), now: 3)
        #expect(machine.state == .paused && machine.snapshot.title == "Paused · you have control" && machine.snapshot.asking == nil)
        machine.apply(.acting(Self.acting, agent: nil), now: 4)
        machine.apply(.paused(byYou: false), now: 5)
        #expect(machine.snapshot.title == "Paused by your agent")
        machine.apply(.acting(Self.acting, agent: nil), now: 6)
        machine.apply(.planEnded(status: "done", text: "Finished: Sign up", handback: false), now: 7)
        #expect(machine.state == .thinking && machine.snapshot.detail == "Finished: Sign up")
        // A password the person types: their turn, then back to the agent.
        machine.apply(.acting(Self.acting, agent: nil), now: 8)
        machine.apply(.planEnded(status: "stopped", text: "", handback: true), now: 9)
        #expect(machine.state == .paused && machine.snapshot.handback && machine.snapshot.title == "Your turn")
        machine.apply(.resumed, now: 10)
        #expect(machine.state == .thinking && !machine.snapshot.handback)
        machine.apply(.end(by: .agent), now: 11)
        #expect(machine.state == .ended && machine.snapshot.title == "Session ended" && machine.snapshot.endedBy == .agent)
        machine.tick(now: 12.1, idleEndMinutes: 10)
        #expect(machine.state == .ended)
        machine.tick(now: 12.21, idleEndMinutes: 10)
        #expect(machine.state == .off)
        // An agent's end is no cooldown: the next call starts a new session.
        machine.apply(.touch(agent: nil), now: 13)
        #expect(machine.state == .thinking)
    }

    @Test func thinkingShrinksAfterNinetySecondsAndAnyCommandBringsItBack() {
        var machine = machine([(0, .touch(agent: nil))])
        machine.tick(now: 89, idleEndMinutes: 10)
        #expect(machine.state == .thinking)
        machine.tick(now: 90, idleEndMinutes: 10)
        #expect(machine.state == .idle)
        machine.apply(.hover(true), now: 91)
        #expect(machine.snapshot.expanded)
        machine.apply(.touch(agent: nil), now: 100)
        #expect(machine.state == .thinking && !machine.snapshot.expanded)
        machine.tick(now: 189, idleEndMinutes: 10)
        machine.apply(.acting(Self.acting, agent: nil), now: 191)
        #expect(machine.state == .acting)
    }

    @Test func aQuietSessionEndsItself() {
        var machine = machine([(0, .touch(agent: nil))])
        machine.tick(now: 90, idleEndMinutes: 10)
        #expect(machine.nextDeadline(idleEndMinutes: 10) == 600)
        machine.tick(now: 600, idleEndMinutes: 10)
        #expect(machine.state == .ended && machine.snapshot.endedBy == .idle)
        // Releasing a hold after the normal idle deadline starts a fresh countdown.
        var held = self.machine([(0, .touch(agent: nil)), (1, .holdNewPlans(true))])
        held.tick(now: 700, idleEndMinutes: 10)
        #expect(held.state == .idle && held.nextDeadline(idleEndMinutes: 10) == nil)
        held.apply(.holdNewPlans(false), now: 710)
        held.tick(now: 711, idleEndMinutes: 10)
        #expect(held.state == .thinking)
        held.tick(now: 1310, idleEndMinutes: 10)
        #expect(held.state == .ended)
        // Never, when the setting says so.
        var never = self.machine([(0, .touch(agent: nil))])
        never.tick(now: 90, idleEndMinutes: 0)
        never.tick(now: 100_000, idleEndMinutes: 0)
        #expect(never.state == .idle)
    }

    @Test func anEndedBarGoesAndTheNextAgentWakesIt() {
        // The person's two-minute hold lives at the hub, which refuses agents' work and wakes no bar; the bar
        // itself shows "Session ended", goes, and wakes for whatever reaches it next.
        var machine = machine([(0, .touch(agent: nil)), (5, .end(by: .person))])
        #expect(machine.state == .ended && machine.snapshot.endedBy == .person)
        #expect(machine.nextDeadline(idleEndMinutes: 10) == 5 + HandsSessionMachine.endedFor)
        machine.tick(now: 6.3, idleEndMinutes: 10)
        #expect(machine.state == .off)
        #expect(machine.nextDeadline(idleEndMinutes: 10) == nil)
        machine.apply(.touch(agent: nil), now: 130)
        #expect(machine.state == .thinking)
    }

    @Test func aLookNeverHidesAPlanAtWork() {
        let machine = machine([(0, .acting(Self.acting, agent: nil)), (1, .looking(app: "Notes", planning: false, agent: nil))])
        #expect(machine.state == .acting)
    }

    @MainActor @Test func theSessionTellsTheHubOnEachChangeOfState() {
        let session = HandsSession()
        var now: TimeInterval = 0
        session.clock = { now }
        var events = [JSONObject]()
        session.emit = { events.append($0) }
        var idleEnds = 0
        session.onIdleEnd = { idleEnds += 1 }
        session.report(.touch(agent: nil))
        session.report(.touch(agent: nil))
        session.report(.acting(Self.acting, agent: nil))
        session.report(.acting(Self.acting, agent: nil))
        #expect(events.map { $0.string("state") } == ["thinking", "acting"])
        #expect(events.allSatisfy { $0.string("kind") == "session.state" && $0["started_at"] != nil })
        session.report(.end(by: .person))
        #expect(events.last?.string("by") == "person")
        #expect(events.allSatisfy { (try? HandsValidator.object("ExecutorEvent", $0)) != nil })
        now = 2
        session.tick()
        #expect(session.snapshot.state == .off)
        // Idle end tells the executor to tidy up.
        let quiet = HandsSession()
        var clock: TimeInterval = 0
        quiet.clock = { clock }
        quiet.onIdleEnd = { idleEnds += 1 }
        quiet.report(.touch(agent: nil))
        clock = 601
        quiet.tick()
        #expect(quiet.snapshot.state == .ended && idleEnds == 1)
    }

    // MARK: Where the bar sits

    private let screen = CGRect(x: 0, y: 25, width: 1440, height: 875)
    private let size = CGSize(width: 520, height: 70)

    @Test func aTargetAtTheTopSendsTheBarToTheBottom() {
        let window = CGRect(x: 300, y: 25, width: 800, height: 600)
        let keepOut = HandsPillPlacement.keepOut(target: CGRect(x: 690, y: 40, width: 60, height: 24), path: [CGPoint(x: 720, y: 52)], window: window)
        #expect(keepOut.count == 3)
        let anchor = HandsPillPlacement.choose(screen: screen, size: size, keepOut: keepOut, current: .topCenter)
        #expect(anchor == .bottomCenter)
        let frame = HandsPillPlacement.frame(anchor, screen: screen, size: size)
        #expect(!keepOut.contains { $0.intersects(frame) })
        #expect(frame.maxY == screen.maxY - HandsPillPlacement.margin)
        // Nothing in the way: top centre.
        #expect(HandsPillPlacement.choose(screen: screen, size: size, keepOut: [], current: nil) == .topCenter)
    }

    @Test func theBarStaysWhereItIsWhileThatIsClear() {
        let lowTarget = HandsPillPlacement.keepOut(target: CGRect(x: 200, y: 500, width: 40, height: 20), path: [], window: nil)
        #expect(HandsPillPlacement.choose(screen: screen, size: size, keepOut: lowTarget, current: .bottomCenter) == .bottomCenter)
        // Moved on when its place is covered: the next clear one, in order.
        let bottom = [CGRect(x: 400, y: 800, width: 600, height: 100)]
        #expect(HandsPillPlacement.choose(screen: screen, size: size, keepOut: bottom, current: .bottomCenter) == .topCenter)
    }

    @Test func everythingBlockedLeavesADotInTheFarCorner() {
        let path = [CGPoint(x: 20, y: 30), CGPoint(x: 1400, y: 890)]
        let keepOut = HandsPillPlacement.keepOut(target: CGRect(x: 0, y: 25, width: 300, height: 875), path: path, window: nil)
        let anchor = HandsPillPlacement.choose(screen: screen, size: size, keepOut: keepOut, current: .topCenter)
        #expect(anchor.isDot)
        // A stroke along the top-left: the dot goes bottom right.
        let corner = HandsPillPlacement.choose(screen: screen, size: size, keepOut: [CGRect(x: 0, y: 0, width: 1440, height: 600),
                                                                                    CGRect(x: 0, y: 0, width: 1100, height: 900)], current: nil)
        #expect(corner == .dot(.bottomRight))
        let dot = HandsPillPlacement.frame(corner, screen: screen, size: CGSize(width: 56, height: 56))
        #expect(dot.maxX == screen.maxX - HandsPillPlacement.margin)
    }

    @Test func theDotSkipsAFarCornerThePathEndsIn() {
        // Every bar place is blocked, and the corner farthest from what must stay clear is where a drag ends:
        // the dot goes to the farthest corner that is clear.
        let keepOut = [CGRect(x: 40, y: 70, width: 1360, height: 800), CGRect(x: 1380, y: 840, width: 60, height: 60),
                       CGRect(x: 50, y: 70, width: 20, height: 20), CGRect(x: 60, y: 80, width: 20, height: 20)]
        let anchor = HandsPillPlacement.choose(screen: screen, size: size, keepOut: keepOut, current: nil)
        #expect(anchor == .dot(.topRight), "\(anchor)")
        let dot = HandsPillPlacement.frame(anchor, screen: screen, size: CGSize(width: HandsPillPlacement.dot, height: HandsPillPlacement.dot))
        #expect(!keepOut.contains { $0.intersects(dot) })
    }

    // MARK: Tidy desktop

    final class FakeDesktop: HandsDesktopSystem {
        var live = [HandsDesktopWindow]()
        var screens = [HandsDesktopDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))]
        var sheets = Set<CGWindowID>()
        var hidden = [pid_t]()
        var minimized = [CGWindowID]()
        var shown = [CGWindowID]()

        var restoresOffScreen = false
        var hideDelay = 0
        private var hiding: pid_t?
        func windows() -> [HandsDesktopWindow] {
            if let pid = hiding {
                if hideDelay == 0 { finishHide(pid) }
                else { hideDelay -= 1 }
            }
            return live
        }
        func displays() -> [HandsDesktopDisplay] { screens }
        func busy(_ window: HandsAgentWindow) -> Bool { sheets.contains(window.id) }
        func hide(pid: pid_t) -> Bool {
            hidden.append(pid)
            if hideDelay > 0 { hiding = pid } else { finishHide(pid) }
            return true
        }
        private func finishHide(_ pid: pid_t) {
            hiding = nil
            live = live.map { $0.pid == pid ? HandsDesktopWindow(id: $0.id, pid: $0.pid, bounds: $0.bounds, onScreen: false) : $0 }
        }
        func unhide(pid: pid_t) -> Bool {
            live = live.map { $0.pid == pid ? HandsDesktopWindow(id: $0.id, pid: $0.pid, bounds: $0.bounds, onScreen: true) : $0 }
            return true
        }
        func minimize(_ window: inout HandsAgentWindow) -> Bool {
            minimized.append(window.id)
            live = live.map { $0.id == window.id ? HandsDesktopWindow(id: $0.id, pid: $0.pid, bounds: $0.bounds, onScreen: false) : $0 }
            return true
        }
        func restore(_ window: HandsAgentWindow) -> Bool {
            shown.append(window.id)
            if restoresOffScreen { return true }
            live = live.map { $0.id == window.id ? HandsDesktopWindow(id: $0.id, pid: $0.pid, bounds: $0.bounds, onScreen: true) : $0 }
            return true
        }

        func add(_ id: CGWindowID, pid: pid_t, x: CGFloat = 100, display: CGFloat = 0) {
            live.append(HandsDesktopWindow(id: id, pid: pid, bounds: CGRect(x: display + x, y: 100, width: 600, height: 400), onScreen: true))
        }
    }

    private func desktop(_ fake: FakeDesktop, max: Int = 2, park: String = "minimize") -> (HandsDesktop, () -> TimeInterval) {
        let desktop = HandsDesktop(system: fake)
        var now: TimeInterval = 0
        desktop.clock = { now += 1; return now }
        desktop.settings = { HandsDesktopSettings(tidy: true, maxVisible: max, park: park, onEnd: "leave") }
        return (desktop, { now })
    }

    @Test func theLeastRecentlyUsedAgentWindowIsTuckedAway() {
        let fake = FakeDesktop()
        for id in [1, 2, 3] as [CGWindowID] { fake.add(id, pid: 50 + pid_t(id)) }
        let (desktop, _) = desktop(fake)
        for id in [1, 2, 3] as [CGWindowID] { desktop.register(id, pid: 50 + pid_t(id), bundle: "app", origin: .opened) }
        desktop.used(1)
        let parked = desktop.enforce(keep: [3])
        #expect(parked.map(\.0) == [2])
        #expect(fake.minimized == [2])
        #expect(desktop.window(2)?.parked == .minimized && desktop.tuckedCount == 1)
        // Using it again brings it back, and the next least recent goes.
        #expect(desktop.unpark(2))
        #expect(fake.shown == [2])
        #expect(desktop.enforce(keep: [2]).map(\.0) == [3])
        #expect(desktop.showAll() == 1)
    }

    @Test func borrowedWindowsAndOpenSheetsAreNeverTucked() {
        let fake = FakeDesktop()
        for id in [1, 2, 3, 4] as [CGWindowID] { fake.add(id, pid: 60) }
        let (desktop, _) = desktop(fake, max: 1)
        desktop.register(1, pid: 60, bundle: "app", origin: .borrowed)
        desktop.register(2, pid: 60, bundle: "app", origin: .opened)
        desktop.register(3, pid: 60, bundle: "app", origin: .launched)
        desktop.register(4, pid: 60, bundle: "app", origin: .opened)
        fake.sheets = [2]
        // A borrowed window never even counts; 2 asks something, 4 is kept: 3 goes.
        #expect(desktop.enforce(keep: [4]).map(\.0) == [3])
        #expect(desktop.window(1)?.parked == nil && desktop.window(2)?.parked == nil)
        // The person's own window stays theirs even if a plan opens it again.
        desktop.register(1, pid: 60, bundle: "app", origin: .opened)
        #expect(desktop.window(1)?.origin == .borrowed)
    }

    @Test func thePersonTakingAWindowBackMakesItTheirs() {
        let fake = FakeDesktop()
        fake.add(1, pid: 70)
        fake.add(2, pid: 71, x: 800)
        let (desktop, _) = desktop(fake, max: 1)
        desktop.register(1, pid: 70, bundle: "a", origin: .opened)
        desktop.register(2, pid: 71, bundle: "b", origin: .opened)
        desktop.adopt(pid: 70)
        #expect(desktop.window(1)?.origin == .borrowed)
        desktop.adopt(at: CGPoint(x: 900, y: 200))
        #expect(desktop.window(2)?.origin == .borrowed)
        #expect(desktop.enforce(keep: []).isEmpty)
    }

    @Test func theBudgetIsPerDisplay() {
        let fake = FakeDesktop()
        fake.screens.append(HandsDesktopDisplay(id: 2, frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080)))
        fake.add(1, pid: 80)
        fake.add(2, pid: 81, display: 1440)
        fake.add(3, pid: 82, display: 1440)
        let (desktop, _) = desktop(fake, max: 1)
        for id in [1, 2, 3] as [CGWindowID] { desktop.register(id, pid: 79 + pid_t(id), bundle: "app", origin: .opened) }
        #expect(desktop.enforce(keep: []).map(\.0) == [2])
        // No limit: nothing is tucked away.
        let (open, _) = self.desktop(fake, max: 0)
        for id in [1, 2, 3] as [CGWindowID] { open.register(id, pid: 79 + pid_t(id), bundle: "app", origin: .opened) }
        #expect(open.enforce(keep: []).isEmpty)
    }

    @Test func aWindowParkedInACornerShowsOnNoDisplay() {
        let displays = [HandsDesktopDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))]
        // AeroSpace keeps other workspaces' windows almost entirely off screen, at a corner.
        #expect(HandsDesktop.display(of: CGRect(x: 1439, y: 899, width: 800, height: 600), in: displays) == nil)
        #expect(HandsDesktop.display(of: CGRect(x: 1100, y: 100, width: 800, height: 600), in: displays) == nil)
        #expect(HandsDesktop.display(of: CGRect(x: 800, y: 100, width: 800, height: 600), in: displays) == 1)
        let fake = FakeDesktop()
        fake.add(1, pid: 90)
        fake.add(2, pid: 90)
        fake.live.append(HandsDesktopWindow(id: 3, pid: 90, bounds: CGRect(x: 1439, y: 899, width: 800, height: 600), onScreen: true))
        let (desktop, _) = desktop(fake, max: 2)
        for id in [1, 2, 3] as [CGWindowID] { desktop.register(id, pid: 90, bundle: "app", origin: .opened) }
        #expect(desktop.enforce(keep: []).isEmpty)
    }

    @Test func autoHidesTheAppOnlyWhenEveryWindowShowingIsTheAgents() {
        let fake = FakeDesktop()
        fake.add(1, pid: 100)
        fake.add(2, pid: 101)
        fake.add(3, pid: 101)
        fake.add(4, pid: 102)
        let (desktop, _) = desktop(fake, max: 1, park: "auto")
        desktop.register(1, pid: 100, bundle: "a", origin: .launched)
        desktop.register(2, pid: 101, bundle: "b", origin: .opened)
        desktop.register(4, pid: 102, bundle: "c", origin: .opened)
        // 101 also shows window 3, the person's: only window 2 is minimized. 100 is all the agent's: hidden.
        let parked = desktop.enforce(keep: [4])
        #expect(parked.map(\.0) == [1, 2])
        #expect(parked.map(\.1) == [.hidden, .minimized])
        #expect(fake.hidden == [100] && fake.minimized == [2])
        // Foveo never hides itself.
        let own = HandsAgentWindow(id: 9, pid: getpid(), bundle: "foveo", origin: .opened, lastUsed: 0)
        #expect(HandsDesktop.how(own, mode: "auto", registry: [own], live: []) == .minimized)
    }

    /// Exercise the executor's registry, window manager messages and end-session command
    /// together, without requiring a local window manager or moving a real window.
    @MainActor @Test func fiveManagedWindowsShareExistingDesktopsAndLeavePersonalWindowsAlone() async throws {
        let system = FakeDesktop()
        let executor = HandsMacExecutor(liveInput: false, desktop: system)
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        executor.gate.begin()
        let desktop = executor.desktop
        let session = HandsSession()
        executor.session = session
        session.report(.touch(agent: nil))
        func displayed() async -> Int {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume(returning: session.snapshot.tucked) }
            }
        }
        var missingReplies = false
        var placements = [CGWindowID: Int]()
        var moves = [CGWindowID]()
        var peak = 0
        func space(_ number: Int, _ ids: [CGWindowID], display: Int = 1, full: Bool = false) -> JSONObject {
            ["id": number + 100, "index": number, "windows": ids, "display": display,
             "is-visible": number == 1, "is-native-fullscreen": full]
        }
        let manager = HandsSpaces { args in
            if missingReplies && args[0] == "query" { return nil }
            if args[0] == "query" && args[1] == "--spaces" {
                return try? JSONSerialization.data(withJSONObject: [
                    space(1, placements.filter { $0.value == 1 }.map(\.key)),
                    space(2, [99]), space(3, [], display: 2), space(4, [], full: true),
                    space(5, placements.filter { $0.value == 5 }.map(\.key))
                ])
            }
            if args[0] == "query", args[1] == "--windows", let id = UInt32(args.last!), let index = placements[id] {
                return try? JSONSerialization.data(withJSONObject: [
                    "id": id, "pid": 800 + id, "space": index, "is-sticky": false, "is-minimized": false,
                    "is-hidden": false, "is-native-fullscreen": false
                ] as JSONObject)
            }
            guard args.count == 4, args[0] == "window", let id = UInt32(args[1]), args[2] == "--space",
                  let destination = Int(args[3]), [1, 5].contains(destination) else { return nil }
            moves.append(id)
            // A move takes effect but the manager stops answering until the next command.
            if id == 1 && destination == 5 { missingReplies = true }
            placements[id] = destination
            system.live = system.live.map { $0.id == id ? HandsDesktopWindow(id: id, pid: $0.pid, bounds: $0.bounds, onScreen: destination == 1) : $0 }
            peak = max(peak, system.live.filter { $0.onScreen && $0.id < 10 }.count)
            return Data()
        }
        desktop.spaces = { manager }
        system.add(90, pid: 803)
        desktop.register(90, pid: 803, bundle: "sample", origin: .borrowed)
        for id in 1...5 as ClosedRange<CGWindowID> {
            system.add(id, pid: 800 + pid_t(id))
            placements[id] = 1
            desktop.register(id, pid: 800 + pid_t(id), bundle: "sample", origin: .opened)
            desktop.enforce(keep: [id])
            missingReplies = false
            if id == 3 {
                #expect(await displayed() == 1)
                #expect(desktop.showAll() == 1 && placements[1] == 1)
                #expect(await displayed() == 0)
                // Show intentionally lifts the limit. Resume work in the other two.
                desktop.used(2)
                desktop.used(3)
                moves.removeAll()
                peak = 0
                desktop.enforce(keep: [3])
                missingReplies = false
            }
        }
        #expect(await displayed() == 3)
        #expect(moves == [1, 2] && desktop.tuckedCount == 3)
        // The only suitable Space is full. A personal sibling prevents hiding the app.
        #expect(system.minimized == [3] && system.hidden.isEmpty)
        system.sheets = [4, 5]
        var activated = [CGWindowID]()
        let blocked = desktop.unpark(1, reserve: true) { activated.append($0.id); return true }
        #expect(!blocked && activated.isEmpty)
        #expect(moves == [1, 2] && desktop.tuckedCount == 3)
        system.sheets = []
        // The app acknowledges the hide before the desktop frees its slot.
        // A premature move back would briefly show three managed windows.
        system.hideDelay = 8
        #expect(desktop.unpark(1, reserve: true))
        #expect(system.hidden == [804] && peak == 2)
        #expect(moves == [1, 2, 1])
        // The person reveals a tucked window and clicks in it, then activates
        // another hidden app. No further work command should be needed to refresh Show.
        system.live = system.live.map { $0.id == 2 ? HandsDesktopWindow(id: 2, pid: 802, bounds: CGRect(x: 900, y: 100, width: 400, height: 400), onScreen: true) : $0 }
        desktop.adopt(at: CGPoint(x: 950, y: 180))
        #expect(await displayed() == 2)
        #expect(system.unhide(pid: 804))
        desktop.adopt(pid: 804)
        #expect(await displayed() == 1)
        desktop.adopt(window: 5)
        // The restore succeeds on another desktop. The named target needs
        // activation after reserving a slot, before Show can forget about it.
        system.restoresOffScreen = true
        let returned = desktop.unpark(3, reserve: true) { target in
            activated.append(target.id)
            system.live = system.live.map { $0.id == target.id ? HandsDesktopWindow(id: $0.id, pid: $0.pid, bounds: $0.bounds, onScreen: true) : $0 }
            return true
        }
        #expect(returned && activated == [3] && system.shown == [3])
        #expect(await displayed() == 0)
        executor.gate.end()
        executor.receive(["id": "end", "kind": "session", "op": "end", "tidy": "hide"])
        let end = try await sink.next()
        #expect(end.string("state") == "ended" && end["hidden"] as? Int == 2)
        #expect(system.hidden == [804, 801] && system.minimized == [3, 3] && desktop.all.isEmpty)
        #expect(system.live.filter(\.onScreen).map(\.id).sorted() == [2, 4, 5, 90])
        withExtendedLifetime(sink) {}
    }

    @Test func aSessionEndLeavesOrHidesItsWindows() {
        let fake = FakeDesktop()
        fake.add(1, pid: 110)
        fake.add(2, pid: 111)
        let (desktop, _) = desktop(fake, max: 0)
        desktop.register(1, pid: 110, bundle: "a", origin: .opened)
        desktop.register(2, pid: 111, bundle: "b", origin: .borrowed)
        #expect(desktop.end(tidy: nil) == 0)
        #expect(fake.minimized.isEmpty && desktop.all.isEmpty)
        desktop.register(1, pid: 110, bundle: "a", origin: .opened)
        desktop.register(2, pid: 111, bundle: "b", origin: .borrowed)
        #expect(desktop.end(tidy: "hide") == 1)
        #expect(fake.minimized == [1])
    }

    @Test func aClosedWindowIsATombstone() {
        let (desktop, _) = desktop(FakeDesktop())
        desktop.register(5, pid: 1, bundle: "a", origin: .opened)
        desktop.tombstone(5)
        #expect(desktop.isTombstone(5) && desktop.window(5) == nil)
        #expect(HandsMacExecutor.closes(["do": "key", "key": "Meta+W"], nil))
        #expect(HandsMacExecutor.closes(["do": "key", "key": "Shift+Meta+w"], nil))
        #expect(HandsMacExecutor.closes(["do": "key", "key": "Meta+q"], nil))
        #expect(!HandsMacExecutor.closes(["do": "key", "key": "Meta+s"], nil))
    }

    @Test func settingsReadFromThePolicy() throws {
        let policy = try HandsValidator.object("Policy", ["desktop": ["max_visible": 3, "on_end": "hide"]] as JSONObject)
        let settings = HandsDesktopSettings(policy: policy)
        #expect(settings == HandsDesktopSettings(tidy: true, maxVisible: 3, park: "auto", onEnd: "hide"))
        let defaults = HandsPolicyStore.defaults
        #expect(HandsDesktopSettings(policy: defaults) == HandsDesktopSettings())
        #expect(defaults["idle_end_minutes"] as? Int == 10)
    }

    // MARK: The bar's layout

    @MainActor @Test func sessionBarAppearances() throws {
        guard let path = ProcessInfo.processInfo.environment["FOVEO_BAR_PROOFS"] else { return }
        for dark in [false, true] {
            for (name, snapshot, dot) in HandsBarProofs.all() {
                let width: CGFloat = name.hasPrefix("narrow") ? 340 : 518
                let host = NSHostingView(rootView: HandsBarView(snapshot: snapshot, dot: dot, availableWidth: width))
                #expect(host.fittingSize.width <= width)
                if snapshot.state == .acting && !dot { #expect(host.fittingSize.height == 70) }
                let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.isOpaque = false
                window.backgroundColor = .clear
                window.contentView = host
                host.setFrameSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
                let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let png = try #require(rep.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: path).appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
            }
        }
    }

    /// Every bar state fits on one capsule (a card when it asks), never wider than a laptop display's third.
    @MainActor @Test func everyBarStateFits() {
        for (name, snapshot, dot) in HandsBarProofs.all() {
            let size = NSHostingView(rootView: HandsBarView(snapshot: snapshot, dot: dot)).fittingSize
            #expect(size.width > 0 && size.width <= 760, "\(name): \(size)")
            #expect(size.height <= (snapshot.state == .asking ? 320 : 110), "\(name): \(size)")
            if dot || (snapshot.state == .idle && !snapshot.expanded) { #expect(size.width <= HandsPillPlacement.dot + 30, "\(name)") }
        }
    }
}

/// The bar in each state, for the layout test and the Light and Dark proofs.
enum HandsBarProofs {
    static func all() -> [(String, HandsSessionSnapshot, Bool)] {
        var base = HandsSessionSnapshot()
        base.agent = "Claude Code"
        base.since = Date().addingTimeInterval(-42)
        func with(_ change: (inout HandsSessionSnapshot) -> Void) -> HandsSessionSnapshot {
            var copy = base
            change(&copy)
            return copy
        }
        return [
            ("looking", with { $0.state = .looking; $0.app = "TextEdit" }, false),
            ("planning", with { $0.state = .looking; $0.app = "Safari"; $0.planning = true }, false),
            ("thinking", with { $0.state = .thinking; $0.detail = "Finished: Fill in the sign-up form" }, false),
            ("unconfirmed", with { $0.state = .thinking; $0.unconfirmed = true; $0.detail = "Check the destination before continuing." }, false),
            ("narrow-unconfirmed", with { $0.state = .thinking; $0.unconfirmed = true }, false),
            ("thinking-held", with { $0.state = .thinking; $0.holdNewPlans = true }, false),
            ("thinking-tucked", with { $0.state = .thinking; $0.tucked = 2; $0.backTo = "Notes" }, false),
            ("idle", with { $0.state = .idle }, false),
            ("idle-hover", with { $0.state = .idle; $0.expanded = true }, false),
            ("acting", with {
                $0.state = .acting
                $0.acting = HandsActing(intent: "Fill in the sign-up form", step: "Filling \u{201C}Name\u{201D}", progress: "3/7")
            }, false),
            ("long", with {
                $0.state = .acting
                $0.acting = HandsActing(intent: "Organise the new project board and review the updated notes with the rest of the design team",
                                       step: "Filling the project description", progress: "12/15", note: "Foveo is using the pointer")
            }, false),
            ("narrow", with {
                $0.state = .acting
                $0.acting = HandsActing(intent: "Update the project board", step: "Moving a shape", progress: "4/5")
            }, false),
            ("narrow-paused", with {
                $0.state = .paused
                $0.pausedByYou = true
                $0.tucked = 3
                $0.backTo = "Notes"
            }, false),
            ("acting-pointer", with {
                $0.state = .acting
                $0.acting = HandsActing(intent: "Sketch the logo", step: "Drawing a stroke", progress: "2/4", note: "Foveo is using the pointer")
            }, false),
            ("acting-dot", with { $0.state = .acting; $0.acting = HandsActing(intent: "Sketch", step: "Dragging", progress: "1/2") }, true),
            ("asking", with {
                $0.state = .asking
                $0.asking = HandsAsking(intent: "Reply to Sam", what: "press Enter in Messages", why: "Return sends what is typed here.",
                                        headsUp: "Heads-up: steps 2–3 couldn't be confirmed", progress: "4/5",
                                        deadline: Date().addingTimeInterval(9 * 60))
            }, false),
            ("narrow-quit", with {
                $0.state = .asking
                $0.asking = HandsAsking(intent: "Finish reviewing the sample document", what: "quit TextEdit",
                                        why: HandsMacExecutor.quitReason, progress: "3/3", deadline: Date().addingTimeInterval(45))
            }, false),
            ("narrow-application-menu", with {
                $0.state = .asking
                $0.asking = HandsAsking(intent: "Change the format of the sample",
                                        what: "choose Format › Make Plain Text in TextEdit",
                                        why: "Menu commands can change this document or the whole app. Check the command before allowing it.",
                                        progress: "2/3", deadline: Date().addingTimeInterval(9 * 60))
            }, false),
            ("asking-menu-countdown", with {
                $0.state = .asking
                $0.asking = HandsAsking(intent: "Tidy the board", what: "open the menu and choose \u{201C}Delete\u{201D} in Freeform",
                                        why: "This point may send, pay or delete. Check the target before allowing it.",
                                        menuClosed: true, progress: "2/3", deadline: Date().addingTimeInterval(42))
            }, false),
            ("paused", with { $0.state = .paused; $0.pausedByYou = true; $0.detail = "Resume when you are ready." }, false),
            ("handback", with { $0.state = .paused; $0.handback = true; $0.detail = "Foveo does not type passwords." }, false),
            ("other-space", with { $0.state = .thinking; $0.otherSpace = "Pages" }, false),
            ("ended", with { $0.state = .ended }, false),
        ]
    }
}
