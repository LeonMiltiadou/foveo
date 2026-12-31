import AppKit
import ApplicationServices
import Carbon
import FoveoAtomics

/// One lock-free 64-bit cell.
final class HandsAtomic: @unchecked Sendable {
    private let cell: OpaquePointer

    init(_ initial: Int64 = 0) { cell = foveo_atomic_create(initial) }
    deinit { foveo_atomic_destroy(cell) }

    var value: Int64 {
        get { foveo_atomic_load(cell) }
        set { foveo_atomic_store(cell, newValue) }
    }

    @discardableResult func exchange(_ value: Int64) -> Int64 { foveo_atomic_exchange(cell, value) }
    @discardableResult func compareExchange(_ expected: Int64, _ desired: Int64) -> Bool {
        foveo_atomic_compare_exchange(cell, expected, desired)
    }

    var double: Double {
        get { Double(bitPattern: UInt64(bitPattern: value)) }
        set { value = Int64(bitPattern: newValue.bitPattern) }
    }
}

enum HandsClockNs {
    static func now() -> Int64 { Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
}

/// The stop gate. The takeover tap writes it, the executor reads it before every step and between the
/// down and up of every gesture. Nothing queues behind it: a closed gate means no new effect starts.
final class HandsGate: @unchecked Sendable {
    enum State: Int64 {
        case idle = 0, running, asking, pausedByYou, pausedByAgent, stoppedByYou, stoppedByAgent
        /// `handsOver` only. Between two plans of a session, still watching for the person.
        case watching
        /// `handsOver` only. The Mac is the person's until they press Resume.
        case taken
    }

    /// With `clients: driver-only`, the person's touch takes the Mac over for good: the plan ends, and nothing
    /// runs until they resume. Otherwise a touch pauses the plan, as it always has.
    var handsOver: Bool {
        get { over.value == 1 }
        set { over.value = newValue ? 1 : 0 }
    }
    private let over = HandsAtomic(0)

    /// The state in the low 8 bits, and above them a count of every Pause and Resume, changed together in one
    /// atomic step: a wait reads both at once (`observe`), so no Pause can slip between two reads.
    private let state = HandsAtomic(State.idle.rawValue)
    /// 1 while a step is being dispatched, for the tests and the log; a takeover mid-step makes it `unknown`.
    let acting = HandsAtomic(0)
    let lastEsc = HandsAtomic(0)
    private let lastInput = HandsAtomic(0)
    // Resume clears the pause grace check, never the history an Allow
    // must compare against before dispatch.
    private let resumedThrough = HandsAtomic(0)
    var inputStamp: Int64 { lastInput.value }
    var recentInput: Bool {
        let last = lastInput.value
        return last > resumedThrough.value && HandsClockNs.now() - last < 2_000_000_000
    }
    /// Why it last paused or stopped, as a small code (see `Reason`).
    let reason = HandsAtomic(0)
    /// The pointer where the plan last left it, in global display points.
    let anchorX = HandsAtomic(0), anchorY = HandsAtomic(0), anchored = HandsAtomic(0)
    /// The pill's frame in global display points (top-left origin): clicks there are the pill's own.
    let pillX = HandsAtomic(0), pillY = HandsAtomic(0), pillW = HandsAtomic(0), pillH = HandsAtomic(0)
    /// Until this moment (uptime ns) pointer movement only moves the anchor: the person just pressed a pill
    /// button (Allow, Skip, Resume) and is moving the pointer away from it, which is not taking over.
    let graceUntil = HandsAtomic(0)
    static let pillGraceNs: Int64 = 1_500_000_000
    /// 1 while a pointer gesture (click_at, drag, stroke) is under way: then a scroll anywhere is a takeover.
    let pointerInFlight = HandsAtomic(0)
    /// The start (uptime ns) of the current burst of real pointer movement, and how far it has travelled.
    let moveStart = HandsAtomic(0)
    let moveTravel = HandsAtomic(0)
    /// Real pointer travel past this within `travelWindowNs` of the first real move is a takeover. A resting
    /// hand on a trackpad jitters a point or two; a deliberate grab clears it in one frame.
    static let travelPoints: Double = 8
    static let travelWindowNs: Int64 = 120_000_000

    /// Where a scroll means the person is taking over (global points, top-left origin): the bound window, its
    /// palettes and sheets, and Foveo's own windows. A scroll in another app (a terminal beside the plan) is not.
    private let zoneLock = NSLock()
    private var scrollZones = [CGRect]()
    private var backgroundPID: pid_t?

    /// Only scoped Accessibility work can share the desktop. Unknown event owners, shared input
    /// and empty geometry keep the conservative behaviour.
    func backgroundWork(in pid: pid_t?) { zoneLock.withLock { backgroundPID = pid } }

    private func unrelated(_ event: CGEvent, key: Bool = false) -> Bool {
        guard pointerInFlight.value == 0 else { return false }
        let destination = event.getIntegerValueField(.eventTargetUnixProcessID)
        return zoneLock.withLock {
            guard let pid = backgroundPID, !scrollZones.isEmpty,
                  destination > 0, destination != Int64(pid), destination != Int64(getpid()) else { return false }
            return key || !scrollZones.contains { $0.contains(event.location) }
        }
    }
    /// Where pause_debug lines go (the local audit log). Set once, before any plan runs.
    private var debugSink: (@Sendable (JSONObject) -> Void)?

    func setScrollZones(_ zones: [CGRect]) { zoneLock.withLock { scrollZones = zones } }
    func setDebugLog(_ sink: (@Sendable (JSONObject) -> Void)?) { zoneLock.withLock { debugSink = sink } }

    func inScrollZone(_ point: CGPoint) -> Bool { zoneLock.withLock { scrollZones.contains { $0.contains(point) } } }

    enum Reason: Int64 {
        case none = 0, pointer, click, scroll, key, escape, doubleEscape, pill, agent, accessibilityRevoked, hotkey
        case password, lock, sleep, unwatched, restart

        var text: String {
            switch self {
            case .none: "pause"
            case .pointer: "pointer"
            case .click: "click"
            case .scroll: "scroll"
            case .key: "key"
            case .escape: "escape"
            case .doubleEscape: "double_escape"
            case .pill: "pill"
            case .agent: "agent"
            case .accessibilityRevoked: "accessibility_revoked"
            case .hotkey: "hotkey"
            case .password: "password"
            case .lock: "lock"
            case .sleep: "sleep"
            case .unwatched: "unwatched"
            case .restart: "restart"
            }
        }
    }

    var current: State { observe().state }

    /// The state and the Pause and Resume count, read in one step. A wait that sees the count change knows a
    /// Pause came, even one already Resumed.
    func observe() -> (state: State, pauses: Int64) {
        let packed = state.value
        return (State(rawValue: packed & 0xFF) ?? .idle, packed >> 8)
    }

    /// Moves to `to` when the state is one of `from` (any state when nil), keeping the count, or adding one.
    @discardableResult
    private func move(from: [State]?, to: State, counted: Bool = false) -> Bool {
        while true {
            let packed = state.value
            guard let now = State(rawValue: packed & 0xFF), from?.contains(now) ?? true else { return false }
            let count = (packed >> 8) + (counted ? 1 : 0)
            if state.compareExchange(packed, count << 8 | to.rawValue) { return true }
        }
    }
    var isRunning: Bool { current == .running }
    var isPaused: Bool { current == .pausedByYou || current == .pausedByAgent }
    var isStopped: Bool { [.stoppedByYou, .stoppedByAgent, .taken].contains(current) }
    var stoppedByPerson: Bool { [.stoppedByYou, .taken].contains(current) }
    var lastReason: Reason { Reason(rawValue: reason.value) ?? .none }

    /// False while the person has the Mac.
    @discardableResult
    func begin() -> Bool {
        // The person may have pressed Resume a moment ago, and still be moving off the bar.
        if current != .watching { graceUntil.value = 0 }
        guard move(from: Self.untaken + [.idle], to: .running) else { return false }
        // Input from a prior plan is history; only input after this plan begins counts as recent.
        resumedThrough.value = lastInput.value
        acting.value = 0
        pointerInFlight.value = 0
        moveStart.value = 0
        moveTravel.double = 0
        lastEsc.value = 0
        reason.value = 0
        anchorAtPointer()
        return true
    }

    private static let untaken: [State] = [.running, .asking, .pausedByYou, .pausedByAgent, .stoppedByYou, .stoppedByAgent, .watching]

    /// The Mac is the person's from this instant. A lock or sleep while they have it counts again, so a Resume
    /// sent before it is too old.
    @discardableResult
    func take(_ why: Reason) -> Bool {
        let away = why == .lock || why == .sleep
        // A password can meet a session's very first plan.
        guard handsOver, move(from: Self.untaken + (away ? [.taken] : why == .password ? [.idle] : []), to: .taken, counted: true) else { return false }
        reason.value = why.rawValue
        let handler = zoneLock.withLock { onTaken }
        handler?(why)
        return true
    }
    /// Told on whichever thread saw it, the tap's included: hand the work on.
    func setOnTaken(_ handler: (@Sendable (Reason) -> Void)?) { zoneLock.withLock { onTaken = handler } }
    private var onTaken: (@Sendable (Reason) -> Void)?

    /// Foveo restarted while the person had the Mac.
    func restoreTaken() {
        handsOver = true
        move(from: nil, to: .taken)
        reason.value = Reason.restart.rawValue
    }

    /// The person's Resume, for the takeover counted as `pauses`: watching again, for the next plan.
    func giveBack(at pauses: Int64, fromTheBar: Bool = true) -> Bool {
        // Counted first, so nothing sees the Mac free without seeing that it was theirs.
        returns.value += 1
        guard state.compareExchange(pauses << 8 | State.taken.rawValue, (pauses + 1) << 8 | State.watching.rawValue) else { return false }
        resumedThrough.value = lastInput.value
        // From their phone there is no pointer to move off the bar: any move is them.
        if fromTheBar { pillGrace() } else {
            graceUntil.value = 0
            anchorAtPointer()
        }
        return true
    }
    /// Goes up each time the person gives the Mac back.
    let returns = HandsAtomic(0)

    /// The person just used the pill: the pointer leaving it for a moment is not a takeover.
    func pillGrace(now: Int64 = HandsClockNs.now()) {
        graceUntil.value = now + Self.pillGraceNs
        anchorAtPointer()
    }

    /// Starts movement tracking from where the pointer is now, so the first real move already counts.
    func anchorAtPointer() {
        if let here = CGEvent(source: nil)?.location { anchor(here) } else { anchored.value = 0 }
    }

    /// A plan ended. While its session goes on (`watch`), so does the watch, and a takeover stands.
    func end(watch: Bool = false) {
        move(from: watch ? Self.untaken : nil, to: watch ? .watching : .idle)
        acting.value = 0
        pointerInFlight.value = 0
        backgroundWork(in: nil)
        setScrollZones([])
    }

    /// The person took over. Only a running or asking plan pauses; a stop always wins.
    @discardableResult
    func pauseByYou(_ why: Reason) -> Bool {
        if handsOver { return take(why) }
        guard move(from: [.running, .asking], to: .pausedByYou, counted: true) else { return false }
        reason.value = why.rawValue
        return true
    }

    @discardableResult
    func pauseByAgent() -> Bool {
        guard move(from: [.running, .asking], to: .pausedByAgent, counted: true) else { return false }
        reason.value = Reason.agent.rawValue
        return true
    }

    func stop(byYou: Bool, _ why: Reason) {
        guard move(from: [.running, .asking, .pausedByYou, .pausedByAgent], to: byYou ? .stoppedByYou : .stoppedByAgent) else { return }
        reason.value = why.rawValue
    }

    /// Only the person's Resume (a pill button) comes back from a pause.
    @discardableResult
    func resume() -> Bool {
        let before = lastInput.value
        guard move(from: [.pausedByYou, .pausedByAgent], to: .running, counted: true) else { return false }
        resumedThrough.value = before
        // Resume is a pill button: moving off it is not a takeover.
        pillGrace()
        return true
    }

    @discardableResult func ask() -> Bool { move(from: [.running], to: .asking) }
    /// The pill was answered (Allow or Skip): moving off it is not a takeover.
    @discardableResult func answered() -> Bool {
        pillGrace()
        return move(from: [.asking], to: .running)
    }

    func anchor(_ point: CGPoint) {
        anchorX.double = Double(point.x)
        anchorY.double = Double(point.y)
        anchored.value = 1
    }

    func setPill(_ frame: CGRect?) {
        pillW.double = Double(frame?.width ?? 0)
        pillH.double = Double(frame?.height ?? 0)
        pillX.double = Double(frame?.minX ?? 0)
        pillY.double = Double(frame?.minY ?? 0)
    }

    /// The bar's frame as the gate knows it (top-left global points), nil while there is none.
    var pillFrame: CGRect? {
        let w = pillW.double, h = pillH.double
        guard w > 0, h > 0 else { return nil }
        return CGRect(x: pillX.double, y: pillY.double, width: w, height: h)
    }

    /// A real click (not on the bar) while a plan is on: the window under it becomes the person's.
    func setHumanClick(_ handler: (@Sendable (CGPoint) -> Void)?) { zoneLock.withLock { humanClick = handler } }
    private var humanClick: (@Sendable (CGPoint) -> Void)?

    func pillContains(_ point: CGPoint) -> Bool {
        let w = pillW.double, h = pillH.double
        guard w > 0, h > 0 else { return false }
        return CGRect(x: pillX.double, y: pillY.double, width: w, height: h).insetBy(dx: -4, dy: -4).contains(point)
    }

    /// Classifies one input event the tap saw, and moves the gate. Lock-free: loads and stores only.
    /// Returns what it decided, for the tests.
    enum Verdict: Equatable { case ours, ignored, paused(Reason), stopped }

    @discardableResult
    func observe(type: CGEventType, event: CGEvent, now: Int64 = HandsClockNs.now()) -> Verdict {
        if HandsSynthetic.isOurs(event, now: now) { return .ours }
        let current = self.current
        // An agent's Stop is no reason to miss the person's touch while the plan unwinds.
        guard ![.idle, .taken, .stoppedByYou].contains(current), handsOver || current != .stoppedByAgent else { return .ignored }
        // The pointer can be over Allow while the person types in the
        // reader. Only a left click can be a button on the bar.
        if type == .keyDown || type == .scrollWheel || type == .rightMouseDown || type == .otherMouseDown ||
            (type == .leftMouseDown && !pillContains(event.location)) {
            lastInput.value = now
        }
        let verdict = classify(type: type, event: event, now: now, current: current)
        if case .paused = verdict { debug(type: type, event: event, now: now) }
        if verdict == .stopped { debug(type: type, event: event, now: now) }
        return verdict
    }

    /// One pause_debug line in the audit log, off the tap's thread: what paused the plan, so a pause nobody
    /// meant can be told from a real takeover afterwards.
    private func debug(type: CGEventType, event: CGEvent, now: Int64) {
        guard let sink = zoneLock.withLock({ debugSink }) else { return }
        let posted = HandsSynthetic.lastPost.value, activated = HandsSynthetic.lastActivation.value
        let dx = event.getDoubleValueField(.mouseEventDeltaX), dy = event.getDoubleValueField(.mouseEventDeltaY)
        let line: JSONObject = [
            "kind": "pause_debug", "time": HandsClock.now(), "type": Int(type.rawValue), "reason": lastReason.text,
            "src_pid": Int(event.getIntegerValueField(.eventSourceUnixProcessID)),
            "state_id": Int(event.getIntegerValueField(.eventSourceStateID)),
            "user_data_match": event.getIntegerValueField(.eventSourceUserData) == HandsSynthetic.tag,
            "deltas": [dx, dy], "dist": (moveTravel.double * 10).rounded() / 10,
            "ms_since_post": posted > 0 ? Int((now - posted) / 1_000_000) : -1,
            "ms_since_foveo_activation": activated > 0 ? Int((now - activated) / 1_000_000) : -1,
        ]
        DispatchQueue.global(qos: .utility).async { sink(line) }
    }

    private func classify(type: CGEventType, event: CGEvent, now: Int64, current: State) -> Verdict {
        let location = event.location
        // Handing over, any use of the Mac counts, in any app and between plans. While Foveo asks, moving the
        // pointer does not: the person is on their way to the answer.
        let handsOver = self.handsOver
        let live = current == .running || handsOver
        switch type {
        case .keyDown:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            let repeated = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if code == Int64(kVK_Escape), !repeated {
                let last = lastEsc.exchange(now)
                if last > 0, now - last <= 500_000_000 {
                    stop(byYou: true, .doubleEscape)
                    return .stopped
                }
                return pauseByYou(.escape) ? .paused(.escape) : .ignored
            }
            guard live else { return .ignored }
            if !handsOver, unrelated(event, key: true) { return .ignored }
            return pauseByYou(.key) ? .paused(.key) : .ignored
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if pillContains(location) { return .ignored }
            if let handler = zoneLock.withLock({ humanClick }) { DispatchQueue.global(qos: .utility).async { handler(location) } }
            guard live else { return .ignored }
            if !handsOver, unrelated(event) { return .ignored }
            return pauseByYou(.click) ? .paused(.click) : .ignored
        case .scrollWheel:
            guard live else { return .ignored }
            // Over what the plan acts in, over Foveo, or anywhere while Foveo's own pointer is busy. Scrolling in
            // another app while Hands works through Accessibility in the background is not taking over.
            guard handsOver || pointerInFlight.value == 1 || pillContains(location) || inScrollZone(location) else { return .ignored }
            return pauseByYou(.scroll) ? .paused(.scroll) : .ignored
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            // Synthetic or system moves (a window coming forward, the cursor warped) carry no hardware motion.
            let dx = event.getDoubleValueField(.mouseEventDeltaX), dy = event.getDoubleValueField(.mouseEventDeltaY)
            guard abs(dx) + abs(dy) > 0 else { return .ignored }
            if anchored.value == 0 {
                anchor(location)
                return .ignored
            }
            // On the pill, or just after the person pressed one of its buttons: follow the pointer.
            if pillContains(location) || now < graceUntil.value {
                anchor(location)
                moveStart.value = 0
                return .ignored
            }
            guard live, current != .asking else {
                // Asking or paused: the person is meant to move (to the pill, or to work). Follow the pointer.
                anchor(location)
                moveStart.value = 0
                return .ignored
            }
            if !handsOver, unrelated(event) {
                lastInput.value = now
                anchor(location)
                moveStart.value = 0
                return .ignored
            }
            // Travel within a short window of the first real move: a hand resting on a trackpad never gets there.
            let start = moveStart.value
            if start == 0 || now - start > Self.travelWindowNs {
                moveStart.value = now
                moveTravel.double = 0
            }
            moveTravel.double += (dx * dx + dy * dy).squareRoot()
            guard moveTravel.double > Self.travelPoints else { return .ignored }
            return pauseByYou(.pointer) ? .paused(.pointer) : .ignored
        default:
            return .ignored
        }
    }
}

/// Foveo's own synthetic input: a private event source whose every event carries a random per-launch
/// tag. An event counts as Foveo's only if the tag matches, it came from this process, and Foveo posted within
/// the last 750 ms (an app slow to deliver a window's first event still gets it late).
final class HandsSynthetic: @unchecked Sendable {
    /// Random each launch, never zero, never published: a constant in an open-source repo is no identity.
    static let tag: Int64 = {
        var value: Int64 = 0
        while value == 0 { value = Int64.random(in: Int64.min...Int64.max) }
        return value
    }()
    static let lastPost = HandsAtomic(0)
    /// When Foveo last brought an app forward (uptime ns), for the pause_debug log.
    static let lastActivation = HandsAtomic(0)
    static let window: Int64 = 750_000_000

    static func isOurs(_ event: CGEvent, now: Int64 = HandsClockNs.now()) -> Bool {
        guard event.getIntegerValueField(.eventSourceUserData) == tag,
              event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid()) else { return false }
        let posted = lastPost.value
        return posted > 0 && now - posted <= window && now >= posted - window
    }

    private let source: CGEventSource?

    init() {
        source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        source?.userData = Self.tag
    }

    /// Tags an event and notes the moment, just before it is posted.
    @discardableResult
    func stamp(_ event: CGEvent) -> CGEvent {
        event.setIntegerValueField(.eventSourceUserData, value: Self.tag)
        event.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(getpid()))
        Self.lastPost.value = HandsClockNs.now()
        return event
    }

    /// Posts one event, to a process when given (keys reach its key window without activating it).
    func post(_ event: CGEvent, pid: pid_t? = nil) {
        stamp(event)
        if let pid { event.postToPid(pid) } else { event.post(tap: .cghidEventTap) }
    }

    func move(to point: CGPoint) -> CGEvent? {
        mouse(.mouseMoved, at: point)
    }

    /// A mouse event from Foveo's own source: right-button types get the right button, and `clickState`
    /// marks the second press of a double click.
    func mouse(_ type: CGEventType, at point: CGPoint, clickState: Int = 0) -> CGEvent? {
        let right: Set<CGEventType> = [.rightMouseDown, .rightMouseUp, .rightMouseDragged]
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
                            mouseButton: right.contains(type) ? .right : .left)
        // Pointer gestures never request modifiers (Control-click would open a menu).
        event?.flags = []
        if clickState > 0 { event?.setIntegerValueField(.mouseEventClickState, value: Int64(clickState)) }
        return event
    }

    /// Address a scroll to a page point without moving the person's pointer.
    func scroll(at point: CGPoint, pixels: Int32) -> CGEvent? {
        let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1,
                            wheel1: pixels, wheel2: 0, wheel3: 0)
        event?.flags = []
        event?.location = point
        return event
    }

    func key(_ code: CGKeyCode, down: Bool, flags: CGEventFlags = []) -> CGEvent? {
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
        event?.flags = flags
        return event
    }

    /// Some responders consume only the first character of each key event.
    /// Swift Character keeps combining marks, surrogate pairs and joined emoji together.
    static func chunks(_ text: String) -> [[UniChar]] {
        text.map { Array(String($0).utf16) }
    }

    func unicode(_ units: [UniChar], down: Bool) -> CGEvent? {
        // A private source can carry a previous shortcut's flags. Use the same explicit
        // flags path for both halves of each character, without releasing physical keys.
        let event = key(0, down: down, flags: [])
        units.withUnsafeBufferPointer { event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
        return event
    }

    /// A key such as "Control+Shift+a" or "Enter", as a key code and modifier flags.
    static func parse(_ key: String) -> (CGKeyCode, CGEventFlags)? {
        var flags = CGEventFlags()
        let parts = HandsRules.chord(key).split(separator: "+").map(String.init)
        for modifier in parts.dropLast() {
            switch modifier {
            case "Control": flags.insert(.maskControl)
            case "Alt": flags.insert(.maskAlternate)
            case "Shift": flags.insert(.maskShift)
            case "Meta": flags.insert(.maskCommand)
            default: return nil
            }
        }
        guard let base = parts.last, let code = keyCodes[base] ?? keyCodes[base.lowercased()] else { return nil }
        return (code, flags)
    }

    private static let keyCodes: [String: CGKeyCode] = {
        var map: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
            "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
            "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4, "5": kVK_ANSI_5,
            "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "Enter": kVK_Return, "Tab": kVK_Tab, "Escape": kVK_Escape, "Backspace": kVK_Delete, "Delete": kVK_ForwardDelete,
            "Space": kVK_Space, "ArrowUp": kVK_UpArrow, "ArrowDown": kVK_DownArrow, "ArrowLeft": kVK_LeftArrow,
            "ArrowRight": kVK_RightArrow, "Home": kVK_Home, "End": kVK_End, "PageUp": kVK_PageUp, "PageDown": kVK_PageDown,
            "F1": kVK_F1, "F2": kVK_F2, "F3": kVK_F3, "F4": kVK_F4, "F5": kVK_F5, "F6": kVK_F6, "F7": kVK_F7,
            "F8": kVK_F8, "F9": kVK_F9, "F10": kVK_F10, "F11": kVK_F11, "F12": kVK_F12,
        ]
        for (letter, code) in map where letter.count == 1 && letter.first!.isLetter { map[letter.uppercased()] = code }
        return map.mapValues { CGKeyCode($0) }
    }()
}

/// The takeover tap: `.cgSessionEventTap` at the head, alive only while a plan runs (with `handsOver`, from a
/// session's first plan until it ends). It needs only the
/// Accessibility permission: `.listenOnly` when listening is already allowed, otherwise `.defaultTap` as a
/// pure pass-through. It never blocks or changes an event; it only moves the gate.
final class HandsTakeover: @unchecked Sendable {
    let gate: HandsGate
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private(set) var listenOnly = false
    private let lock = NSLock()

    init(gate: HandsGate) { self.gate = gate }

    var isActive: Bool { lock.withLock { tap != nil } }

    private static let mask: CGEventMask = {
        let types: [CGEventType] = [.keyDown, .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
                                    .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        return types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
    }()

    /// Starts the tap. False when Accessibility is not granted (the pill and the hotkey still stop).
    @discardableResult
    func start() -> Bool {
        if isActive { return true }
        guard AXIsProcessTrusted() else { return false }
        let listen = CGPreflightListenEventAccess()
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let takeover = Unmanaged<HandsTakeover>.fromOpaque(info).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                takeover.reenable()
                return Unmanaged.passUnretained(event)
            }
            takeover.gate.observe(type: type, event: event)
            return Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                           options: listen ? .listenOnly : .defaultTap, eventsOfInterest: Self.mask,
                                           callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            Log.app.error("hands.tap.failed")
            return false
        }
        let loopSource = CFMachPortCreateRunLoopSource(nil, port, 0)
        lock.withLock {
            tap = port
            source = loopSource
            listenOnly = listen
        }
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self else { ready.signal(); return }
            let loop = CFRunLoopGetCurrent()
            self.lock.withLock { self.runLoop = loop }
            CFRunLoopAddSource(loop, loopSource, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            // Accessibility revoked mid-plan: tear down at once and stop.
            let watchdog = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self, !AXIsProcessTrusted() else { return }
                if !self.gate.take(.accessibilityRevoked) { self.gate.stop(byYou: true, .accessibilityRevoked) }
                self.stop()
            }
            RunLoop.current.add(watchdog, forMode: .common)
            ready.signal()
            CFRunLoopRun()
            watchdog.invalidate()
        }
        thread.name = "foveo.hands.takeover"
        thread.qualityOfService = .userInteractive
        lock.withLock { self.thread = thread }
        thread.start()
        ready.wait()
        Log.app.notice("hands.tap.started mode=\(listen ? "listen" : "pass-through", privacy: .public)")
        return true
    }

    private func reenable() {
        guard AXIsProcessTrusted(), let tap = lock.withLock({ tap }) else { return }
        // What the person did in the gap is unknown, so handing over it counts as theirs.
        gate.take(.unwatched)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func stop() {
        lock.lock()
        let port = tap, loop = runLoop, loopSource = source
        tap = nil
        source = nil
        runLoop = nil
        thread = nil
        lock.unlock()
        guard let port else { return }
        CGEvent.tapEnable(tap: port, enable: false)
        if let loop, let loopSource { CFRunLoopRemoveSource(loop, loopSource, .commonModes) }
        CFMachPortInvalidate(port)
        if let loop { CFRunLoopStop(loop) }
        Log.app.notice("hands.tap.stopped")
    }
}
