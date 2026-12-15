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

/// What the pill and brackets show. Built by the executor, drawn by `HandsHUD` on the main thread.
struct HandsHUDState: Equatable {
    enum Mode: Equatable { case running, paused(byYou: Bool), asking, done, stopped, handback }
    var mode: Mode
    var intent: String
    var step: String
    var target: CGRect?
    var ripple = false
    /// "Back to <app>" when Foveo had to bring an app forward for real pointer or key input.
    var backTo: String?
    var pointerNote: String?
}

@MainActor
protocol HandsHUDPresenting: AnyObject {
    func show(_ state: HandsHUDState)
    func hide(after seconds: TimeInterval)
    /// The pill's frame in global display points (top-left origin), so clicks on it are not a takeover.
    var pillFrame: CGRect? { get }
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
    private let synthetic = HandsSynthetic()
    private let refs = HandsRefs()
    private let refsLock = NSLock()
    private let lookQueue = DispatchQueue(label: "foveo.hands.mac.look", qos: .userInitiated)
    private let runQueue = DispatchQueue(label: "foveo.hands.mac.run", qos: .userInitiated)
    private let mailbox = Mailbox()
    /// False in tests and in Foveo Dev: no takeover tap and no synthetic events, Accessibility only.
    let liveInput: Bool
    /// The pace the person chose in Settings. Calm there means every plan runs calm.
    var personPace: () -> String = { "calm" }
    @MainActor weak var hud: HandsHUDPresenting?
    /// Ask-first apps the person allowed in the pill this session, by bundle id.
    private var allowedApps = Set<String>()
    private var electronWoken = Set<pid_t>()
    private var current: String?
    private var earlyStop = [String: String]()
    private let stateLock = NSLock()

    init(liveInput: Bool) {
        self.liveInput = liveInput
        takeover = HandsTakeover(gate: gate)
    }

    // MARK: Mailbox: decisions from the hub and answers from the pill

    final class Mailbox: @unchecked Sendable {
        private let condition = NSCondition()
        private var decisions = [Int: String]()
        private var answer: String?
        private var asking = false

        func decide(_ step: Int, _ decision: String) {
            condition.withLock { decisions[step] = decision; condition.broadcast() }
        }

        func waitDecision(_ step: Int, timeout: TimeInterval, gate: HandsGate) -> String? {
            let deadline = Date().addingTimeInterval(timeout)
            return condition.withLock {
                while decisions[step] == nil, !gate.isStopped, Date() < deadline { condition.wait(until: min(deadline, Date().addingTimeInterval(0.05))) }
                return decisions.removeValue(forKey: step)
            }
        }

        func beginAsk() { condition.withLock { answer = nil; asking = true } }

        func answer(_ value: String) {
            condition.withLock {
                guard asking else { return }
                answer = value
                asking = false
                condition.broadcast()
            }
        }

        func waitAnswer(timeout: TimeInterval, gate: HandsGate) -> String {
            let deadline = Date().addingTimeInterval(timeout)
            return condition.withLock {
                while answer == nil, Date() < deadline {
                    if gate.isStopped { asking = false; return "stop" }
                    if gate.isPaused { asking = false; return "skip" }
                    condition.wait(until: min(deadline, Date().addingTimeInterval(0.05)))
                }
                asking = false
                return answer ?? "timeout"
            }
        }

        func reset() { condition.withLock { decisions.removeAll(); answer = nil; asking = false } }
    }

    // MARK: Pill buttons (main thread)

    /// The run loop notices the pause and reports it, whoever caused it.
    func pausePressed() { gate.pauseByYou(.pill) }
    func resumePressed() { if gate.resume() { resumed() } }
    func stopPressed() {
        gate.stop(byYou: true, .pill)
        mailbox.answer("stop")
    }
    func answerPressed(_ answer: String) { mailbox.answer(answer) }
    /// The global stop shortcut, the backstop when the tap is not available.
    func hotkeyStop() { gate.stop(byYou: true, .hotkey) }

    private var planId: String? { stateLock.withLock { current } }
    private var pausedNotified = false

    private func paused(byYou: Bool) {
        guard let planId else { return }
        if byYou { sink?.event(["kind": "human.took_over", "plan_id": planId, "reason": gate.lastReason.text]) }
        show(.paused(byYou: byYou), intent: byYou ? "Paused - you have control" : "Paused by your agent",
             step: byYou ? "Resume when you are ready." : "Resume to let it carry on.")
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
            mailbox.decide(command["step"] as? Int ?? 0, command.string("decision"))
        case "look":
            lookQueue.async { [self] in reply(id) { try look(command["input"] as? JSONObject ?? [:]) } }
        case "preview":
            lookQueue.async { [self] in reply(id) { try preview(command["plan"] as? JSONObject ?? [:]) } }
        case "run":
            runQueue.async { [self] in reply(id) { try run(command) } }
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
                    hop.result = work?()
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

    func targets() -> [JSONObject] {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var seenFront = false
        return HandsWindows.list().compactMap { info -> JSONObject? in
            guard HandsGuard.stop(pid: info.pid, window: info.id, title: info.title) == nil else { return nil }
            var target: JSONObject = ["id": "window:\(info.id)", "surface": "mac", "app": String(info.app.prefix(200))]
            if !info.title.isEmpty { target["title"] = String(info.title.prefix(300)) }
            if info.pid == front, !seenFront { target["active"] = true; seenFront = true }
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
        var binding: JSONObject { ["surface": "mac", "app": String(app.prefix(200)), "window": Int(id)] }
    }

    private func bind(_ target: String?) throws -> Bound {
        let windows = HandsWindows.list()
        let info: HandsWindows.Info
        if let target {
            guard target.hasPrefix("window:"), let number = UInt32(target.dropFirst(7)),
                  let found = windows.first(where: { $0.id == number }) else { throw Failure(code: "window_closed") }
            info = found
        } else {
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            guard let found = windows.first(where: { $0.pid == front && HandsGuard.stop(pid: $0.pid, window: $0.id, title: $0.title) == nil })
                ?? windows.first(where: { HandsGuard.stop(pid: $0.pid, window: $0.id, title: $0.title) == nil }) else {
                throw Failure(code: "no_window")
            }
            info = found
        }
        wake(info.pid)
        let found: (AXUIElement, String)? = Self.onOwner(info.pid) {
            guard let element = HandsWindows.element(for: info.id, pid: info.pid) else { return nil }
            HandsAX.setTimeout(element)
            return (element, HandsAX.string(element, kAXTitleAttribute) ?? info.title)
        }
        guard let (element, title) = found else { throw Failure(code: "unsupported") }
        if let stop = HandsGuard.stop(pid: info.pid, window: info.id, title: title) { throw Failure(code: stop.rawValue) }
        let app = NSRunningApplication(processIdentifier: info.pid)
        return Bound(id: info.id, pid: info.pid, window: element, app: app?.localizedName ?? info.app,
                     bundle: app?.bundleIdentifier ?? "", title: title)
    }

    /// Electron and Chromium shells expose their tree only when asked: once per process, never
    /// `AXEnhancedUserInterface` (it breaks window managers and animations).
    private func wake(_ pid: pid_t) {
        guard pid != getpid(), !stateLock.withLock({ electronWoken.contains(pid) }) else { return }
        stateLock.withLock { _ = electronWoken.insert(pid) }
        guard let url = NSRunningApplication(processIdentifier: pid)?.bundleURL,
              FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path)
        else { return }
        let app = AXUIElementCreateApplication(pid)
        HandsAX.setTimeout(app, HandsAX.wakeTimeout)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    // MARK: Look

    struct Outline {
        var text: String
        var partial: Bool
    }

    private func line(_ node: HandsNode, ref: String) -> String {
        let name = node.name.replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")").replacingOccurrences(of: "\"", with: "'")
        var text = "\(node.role.isEmpty ? "element" : node.role)\(name.isEmpty ? "" : " \"\(HandsAX.clean(name, 80))\"") [\(ref)]"
        if node.secure { return text + " (secure field: value hidden, Foveo will not type here)" }
        if let checked = node.checked { text += checked ? " checked" : " unchecked" }
        else if ["textbox", "searchbox", "combobox", "slider", "spinbutton"].contains(node.role), let value = node.valueText, !value.isEmpty {
            text += " value=\"\(HandsAX.clean(value, 40).replacingOccurrences(of: "\"", with: "'"))\""
        }
        if !node.enabled { text += " disabled" }
        if node.focused { text += " focused" }
        return text
    }

    private func outline(_ bound: Bound, scope: AXUIElement? = nil, find: String? = nil, full: Bool = false, maxChars: Int = 4800) -> Outline {
        Self.onOwner(bound.pid) { outlineNow(bound, scope: scope, find: find, full: full, maxChars: maxChars) }
    }

    private func outlineNow(_ bound: Bound, scope: AXUIElement?, find: String?, full: Bool, maxChars: Int) -> Outline {
        refsLock.lock()
        defer { refsLock.unlock() }
        refs.nextGeneration()
        var lines = ["window \"\(HandsAX.clean(bound.title, 80))\" (\(bound.app)) [window:\(bound.id)]"]
        var chars = lines[0].count
        var more = 0
        let want = find.map { HandsAX.clean($0).lowercased() }
        var included = [ObjectIdentifier: Int]()
        _ = included
        var depthOf = [HandsRefs.AXElementKey: Int]()
        let partial = HandsAX.walk(scope ?? bound.window, budget: 0.25) { node, _, parents in
            let interactive = HandsAX.interactive.contains(node.role)
            var include: Bool
            if let want {
                include = !want.isEmpty && (node.name.lowercased().contains(want) || (node.valueText?.lowercased().contains(want) ?? false))
            } else {
                include = interactive || node.secure || (HandsAX.context.contains(node.role) && !node.name.isEmpty && node.role != "window")
                if full, !include { include = !node.name.isEmpty && ["text", "img", "heading"].contains(node.role) }
            }
            if node.frame.map({ $0.width < 1 || $0.height < 1 }) == true, !node.focused { include = false }
            guard include else { return true }
            let depth = want != nil ? 0 : (parents.reversed().lazy.compactMap { depthOf[HandsRefs.AXElementKey(element: $0.element)] }.first.map { $0 + 1 } ?? 0)
            depthOf[HandsRefs.AXElementKey(element: node.element)] = depth
            let text = String(repeating: "  ", count: min(depth, 8) + 1) + line(node, ref: refs.register(node))
            if chars + text.count + 1 > maxChars { more += 1; return true }
            chars += text.count + 1
            lines.append(text)
            return true
        }
        if more > 0 { lines.append("… \(more) more (narrow with find or scope)") }
        if lines.count == 1 { lines.append(want != nil ? "  (nothing matches)" : "  (no controls Foveo can see in this window)") }
        return Outline(text: lines.joined(separator: "\n"), partial: partial || more > 0)
    }

    private func look(_ input: JSONObject) throws -> JSONObject {
        let bound = try bind(input["target"] as? String)
        var scope: AXUIElement?
        if let ref = input["scope"] as? String {
            switch Self.onOwner(bound.pid, { refsLock.withLock { refs.resolve(ref) } }) {
            case .success(let node): scope = node.element
            case .failure(let failure): throw Failure(code: failure.rawValue)
            }
        }
        let maxChars = (input["max_tokens"] as? Int ?? 1200) * 4
        let result = outline(bound, scope: scope, find: input["find"] as? String, full: input.string("detail") == "full", maxChars: maxChars)
        var out: JSONObject = ["generation": refsLock.withLock { refs.generation }, "binding": bound.binding, "outline": result.text]
        if result.partial { out["partial"] = true }
        return out
    }

    // MARK: Resolving targets at the moment a step runs

    private static let aliases: [String: Set<String>] = [
        "textbox": ["textbox", "searchbox"], "searchbox": ["searchbox", "textbox"], "switch": ["switch", "checkbox"],
        "checkbox": ["checkbox", "switch"], "popup": ["combobox"], "select": ["combobox"],
    ]

    enum Resolved {
        case node(HandsNode, ref: String)
        case failed(String, candidates: [String])
    }

    private func resolve(_ target: JSONObject, in bound: Bound) -> Resolved {
        Self.onOwner(bound.pid) { resolveNow(target, in: bound) }
    }

    private func resolveNow(_ target: JSONObject, in bound: Bound) -> Resolved {
        if let ref = target["ref"] as? String {
            let result = refsLock.withLock { refs.resolve(ref) }
            switch result {
            case .success(let node):
                if let window = HandsAX.windowID(node.element), window != bound.id { return .failed("stale_ref", candidates: []) }
                return .node(node, ref: ref)
            case .failure(let failure): return .failed(failure.rawValue, candidates: [])
            }
        }
        var root = bound.window
        if let within = target["within"] as? String {
            switch refsLock.withLock({ refs.resolve(within) }) {
            case .success(let node): root = node.element
            case .failure(let failure): return .failed(failure.rawValue, candidates: [])
            }
        }
        var exact = [HandsNode](), partial = [HandsNode]()
        if let role = target["role"] as? String {
            let roles = Self.aliases[role] ?? [role]
            let want = HandsAX.clean(target.string("name")).lowercased()
            HandsAX.walk(root, budget: 0.4) { node, _, _ in
                guard roles.contains(node.role) else { return true }
                let name = node.name.lowercased()
                if name == want { exact.append(node) } else if !want.isEmpty, name.contains(want) { partial.append(node) }
                return true
            }
        } else {
            let want = HandsAX.clean(target.string("text")).lowercased()
            var matches = [(HandsNode, [HandsNode])]()
            HandsAX.walk(root, budget: 0.4) { node, _, parents in
                if node.name.lowercased().contains(want) || (node.valueText?.lowercased().contains(want) ?? false) {
                    matches.append((node, parents))
                }
                return true
            }
            // Keep the deepest matches, lifted to the control that holds them.
            let keys = Set(matches.map { HandsRefs.AXElementKey(element: $0.0.element) })
            for (node, parents) in matches {
                if matches.contains(where: { $0.1.contains { CFEqual($0.element, node.element) } }) && !HandsAX.interactive.contains(node.role) { continue }
                let lifted = HandsAX.interactive.contains(node.role) ? node : parents.reversed().first { HandsAX.interactive.contains($0.role) } ?? node
                if !exact.contains(where: { CFEqual($0.element, lifted.element) }) { exact.append(lifted) }
            }
            _ = keys
            if let nth = target["nth"] as? Int {
                guard nth < exact.count else { return .failed("not_found", candidates: []) }
                let node = exact[nth]
                return .node(node, ref: refsLock.withLock { refs.register(node) })
            }
        }
        let found = exact.isEmpty ? partial : exact
        if found.count == 1 { return .node(found[0], ref: refsLock.withLock { refs.register(found[0]) }) }
        if found.isEmpty { return .failed("not_found", candidates: []) }
        let candidates = refsLock.withLock { found.prefix(8).map { line($0, ref: refs.register($0)) } }
        return .failed("ambiguous_target", candidates: candidates)
    }

    private func present(_ target: JSONObject, _ bound: Bound) -> Bool {
        if case .node = resolve(target, in: bound) { return true }
        return false
    }

    // MARK: Preview

    private static let typing: Set<String> = ["fill", "type", "key", "select"]

    private func tier(_ step: JSONObject, _ node: HandsNode?) -> String {
        if node?.secure == true, Self.typing.contains(step.string("do")) || step.string("do") == "focus" { return "blocked" }
        let label = node?.name ?? HandsRules.targetLabel(step)
        if HandsRules.submitWordVerbs.contains(step.string("do")), HandsRules.words(label).contains(where: HandsRules.submitWords.contains) { return "submit" }
        return HandsRules.verbTiers[step.string("do")] ?? "write"
    }

    private func preview(_ plan: JSONObject) throws -> JSONObject {
        let bound = try bind(plan["target"] as? String)
        let steps = plan["steps"] as? [JSONObject] ?? []
        let previews: [JSONObject] = steps.enumerated().map { index, step in
            if step.string("do") == "open" { return ["i": index + 1, "resolved": "now", "tier": "blocked"] }
            guard let target = step["target"] as? JSONObject, let ref = target["ref"] as? String else {
                return ["i": index + 1, "resolved": "late", "tier": "unknown"]
            }
            guard case .node(let node, _) = resolve(target, in: bound) else { return ["i": index + 1, "resolved": "late", "tier": "unknown"] }
            var entry: JSONObject = ["i": index + 1, "resolved": "now", "tier": tier(step, node), "ref": ref,
                                     "fingerprint": String(node.fingerprint.prefix(200))]
            if !node.role.isEmpty { entry["role"] = node.role }
            if !node.name.isEmpty { entry["name"] = String(node.name.prefix(200)) }
            return entry
        }
        return ["generation": refsLock.withLock { refs.generation }, "binding": bound.binding, "steps": previews]
    }

    // MARK: Run

    struct Outcome {
        var status = "ok"
        var effect: String?
        var stop: String?
        var detail: String?
        var interrupted = false
    }

    private static let reasonText: [String: String] = [
        "ambiguous_target": "Two or more controls match that target. Use one of these refs:",
        "stale_ref": "That ref is gone or changed since the look. Fresh refs:",
        "not_found": "Nothing in the window matches that target. Fresh refs:",
        "window_closed": "The window closed.",
        "dialog": "A dialog or sheet opened. The person can answer it; look again afterwards.",
        "secure_field": "That is a password field. Foveo hands it to the person and never types there.",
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
        "not_supported": "That verb is for browser tabs. Fresh refs:",
        "step_failed": "The step did not work. Fresh refs:",
        "denied": "The step was not allowed.",
        "pause_timeout": "The plan stayed paused too long and was stopped.",
        "accessibility_revoked": "Accessibility permission was turned off, so Hands stopped.",
        "app_declined": "The person did not allow Foveo to use this app.",
    ]

    private func show(_ mode: HandsHUDState.Mode, intent: String, step: String, target: CGRect? = nil, ripple: Bool = false,
                      backTo: String? = nil, pointer: String? = nil) {
        let state = HandsHUDState(mode: mode, intent: intent, step: step, target: target, ripple: ripple, backTo: backTo, pointerNote: pointer)
        DispatchQueue.main.async { [weak self] in
            guard let self, let hud = self.hud else { return }
            hud.show(state)
            self.gate.setPill(hud.pillFrame)
        }
    }

    private func label(_ step: JSONObject, _ name: String?) -> String {
        let quoted = (name ?? HandsRules.targetLabel(step)).isEmpty ? "" : " \"\(HandsAX.clean(name ?? HandsRules.targetLabel(step), 40))\""
        switch step.string("do") {
        case "press": return "Clicking\(quoted)"
        case "fill": return "Filling\(quoted)"
        case "type": return "Typing\(quoted.isEmpty ? "" : " in\(quoted)")"
        case "key": return "Pressing \(step.string("key"))"
        case "select": return "Choosing \"\(HandsAX.clean(step.string("option"), 40))\""
        case "toggle": return "Turning\(quoted) \((step["on"] as? Bool ?? true) ? "on" : "off")"
        case "scroll": return "Scrolling"
        case "hover": return "Pointing at\(quoted)"
        case "focus": return "Focusing\(quoted)"
        case "wait": return "Waiting"
        case "assert": return "Checking"
        default: return step.string("do").capitalized
        }
    }

    private func askText(_ step: JSONObject, _ name: String?, app: String) -> String {
        let what = label(step, name).replacingOccurrences(of: "Clicking", with: "press").replacingOccurrences(of: "Pressing", with: "press")
        return "About to \(what.prefix(1).lowercased() + what.dropFirst()) in \(app)"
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

    private func run(_ command: JSONObject) throws -> JSONObject {
        let planId = command.string("plan_id")
        let plan = command["plan"] as? JSONObject ?? [:]
        let steps = plan["steps"] as? [JSONObject] ?? []
        let ask = Set(command["ask"] as? [Int] ?? [])
        let approval = command.string("approval")
        let intent = plan.string("intent")
        let pace = personPace() == "calm" ? "calm" : plan.string("pace")
        var results: [JSONObject] = steps.indices.map { ["i": $0 + 1, "status": "not_run"] }
        func finish(_ status: String, _ reason: String? = nil, context: String? = nil) -> JSONObject {
            var out: JSONObject = ["status": status, "steps": results]
            if let reason, !reason.isEmpty { out["reason"] = String(reason.prefix(64)) }
            if let context, !context.isEmpty { out["context"] = String((context + "\n\n" + HandsRules.note).prefix(16000)) }
            return out
        }

        var bound: Bound
        do { bound = try bind(plan["target"] as? String) }
        catch let failure as Failure {
            let status = ["foveo_ui", "system_security", "browser_window"].contains(failure.code) ? "denied" : "error"
            return finish(status, failure.code, context: Self.reasonText[failure.code])
        }
        // The hub approved one window. Never run anywhere else.
        if let approved = command["binding"] as? JSONObject, let window = approved["window"] as? Int, window != Int(bound.id) {
            return finish("error", "window_changed")
        }

        mailbox.reset()
        gate.begin()
        stateLock.withLock { current = planId }
        let early = stateLock.withLock { earlyStop.removeValue(forKey: planId) }
        if early == "stop" { gate.stop(byYou: false, .agent) } else if early == "pause" { gate.pauseByAgent() }
        let tapOn = liveInput && takeover.start()
        if liveInput, !tapOn { Log.app.notice("hands.tap.unavailable") }
        let hotkey = liveInput
        if hotkey { DispatchQueue.main.async { HandsStopHotKey.register { [weak self] in self?.hotkeyStop() } } }
        defer {
            takeover.stop()
            gate.end()
            stateLock.withLock { current = nil }
            if hotkey { DispatchQueue.main.async { HandsStopHotKey.unregister() } }
        }
        let settle = HandsSettle(pid: bound.pid)
        show(gate.isPaused ? .paused(byYou: false) : .running, intent: intent, step: "Step 1/\(steps.count)")
        let before = plan.string("finish") == "diff" ? outline(bound, maxChars: 6000).text : ""

        var cursor = 0
        var stop: (status: String, reason: String, detail: String?, candidates: [String])?
        var backTo: String?
        var pausedAt: Date?
        var handback = false

        // Ask-first apps: terminals, password managers, Keychain Access, System Settings.
        if HandsGuard.askFirst(pid: bound.pid), !stateLock.withLock({ allowedApps.contains(bound.bundle) }) {
            sink?.event(["kind": "step.asking", "plan_id": planId, "step": 1, "do": steps.first?.string("do") ?? "press"])
            gate.ask()
            mailbox.beginAsk()
            show(.asking, intent: intent, step: "Let Foveo use \(bound.app) for this plan?")
            let answer = mailbox.waitAnswer(timeout: 9 * 60, gate: gate)
            gate.answered()
            switch answer {
            case "allow": stateLock.withLock { _ = allowedApps.insert(bound.bundle) }
            case "stop", "timeout": stop = ("stopped_by_user", "stopped_by_user", nil, [])
            default: stop = ("denied", "app_declined", nil, [])
            }
        }

        while stop == nil, cursor < steps.count {
            if gate.isPaused {
                if pausedAt == nil {
                    pausedAt = Date()
                    paused(byYou: gate.current == .pausedByYou)
                }
                Thread.sleep(forTimeInterval: 0.03)
                if let since = pausedAt, Date().timeIntervalSince(since) > 9 * 60 { gate.stop(byYou: false, .agent); stop = ("stopped", "pause_timeout", nil, []) }
                continue
            }
            if pausedAt != nil {
                pausedAt = nil
                show(.running, intent: intent, step: "Step \(cursor + 1)/\(steps.count)")
            }
            if gate.isStopped { break }
            let index = cursor
            let n = index + 1
            let step = steps[index]
            let verb = step.string("do")

            // The binding is re-checked before every step.
            let window = bound.window, id = bound.id
            let title: String?? = Self.onOwner(bound.pid) {
                HandsAX.isGone(window) || HandsAX.windowID(window) != id ? nil : .some(HandsAX.string(window, kAXTitleAttribute))
            }
            guard let title else {
                stop = ("error", "window_closed", nil, [])
                break
            }
            bound.title = title ?? bound.title
            if let hard = HandsGuard.stop(pid: bound.pid, window: bound.id, title: bound.title) {
                stop = ("denied", hard.rawValue, nil, [])
                break
            }
            if Self.typing.contains(verb) || verb == "fill", HandsGuard.secureInputOn {
                stop = ("stopped", "secure_input", nil, [])
                handback = true
                break
            }
            if verb == "open" {
                results[index] = ["i": n, "status": "failed"]
                stop = ("stopped", "not_supported", "open loads a URL in a browser tab; it does nothing in a Mac window.", [])
                break
            }

            // Resolve the target now, at the moment the step runs.
            var node: HandsNode?
            var name: String?
            if let target = step["target"] as? JSONObject {
                switch resolve(target, in: bound) {
                case .failed(let reason, let candidates):
                    results[index] = ["i": n, "status": "failed"]
                    stop = ("stopped", reason, nil, candidates)
                case .node(let found, _):
                    node = found
                    name = found.name
                }
                if stop != nil { break }
                if node?.secure == true, Self.typing.contains(verb) || verb == "focus" {
                    stop = ("stopped", "secure_field", nil, [])
                    handback = true
                    break
                }
            }
            let lateSubmit = node != nil && tier(step, node) == "submit" && !ask.contains(n)

            // Send, delete, pay: ask first.
            if ask.contains(n) || lateSubmit {
                var decision = "ask_human"
                if approval == "builtin" || lateSubmit {
                    sink?.event(["kind": "decision.request", "plan_id": planId, "step": n, "do": verb, "tier": "submit"])
                    let waited = mailbox.waitDecision(n, timeout: approval == "builtin" ? 15 : 9 * 60, gate: gate)
                    decision = waited ?? (approval == "builtin" ? "ask_human" : "deny")
                }
                if gate.isStopped { break }
                if decision == "deny" {
                    stop = ("denied", "denied", nil, [])
                    break
                }
                if decision == "ask_human" {
                    sink?.event(["kind": "step.asking", "plan_id": planId, "step": n, "do": verb])
                    gate.ask()
                    mailbox.beginAsk()
                    show(.asking, intent: intent, step: askText(step, name, app: bound.app), target: node?.frame.map(Self.cocoa))
                    let answer = mailbox.waitAnswer(timeout: 9 * 60, gate: gate)
                    gate.answered()
                    if answer == "stop" || answer == "timeout" || gate.isStopped {
                        if !gate.isStopped { gate.stop(byYou: answer == "stop", .pill) }
                        stop = answer == "timeout" ? ("stopped", "pause_timeout", nil, []) : ("stopped_by_user", "stopped_by_user", nil, [])
                        break
                    }
                    if gate.isPaused { continue }
                    if answer == "skip" {
                        results[index] = ["i": n, "status": "not_run"]
                        cursor += 1
                        show(.running, intent: intent, step: "Skipped step \(n)")
                        continue
                    }
                }
            }
            guard gate.isRunning else { continue }

            sink?.event(["kind": "step.started", "plan_id": planId, "step": n, "do": verb])
            // A Stop or Pause may have landed while that was in flight: nothing is dispatched after it.
            guard gate.isRunning else { continue }
            let frame = node?.frame.map(Self.cocoa)
            show(.running, intent: intent, step: "Step \(n)/\(steps.count) · \(label(step, name))", target: frame, backTo: backTo)
            guard dwell(pace == "fast" ? 0.04 : 0.32) else { continue }

            let started = Date()
            gate.acting.value = 1
            let sheetsBefore = modalCount(bound)
            Self.onOwner(bound.pid) { settle.begin() }
            // A wait keeps its own thread (it re-resolves on the owner as it polls), so the pill stays live.
            var outcome = verb == "wait"
                ? perform(step, node: node, bound: bound, pace: pace, settle: settle, backTo: &backTo)
                : Self.onOwner(bound.pid) { perform(step, node: node, bound: bound, pace: pace, settle: settle, backTo: &backTo) }
            gate.acting.value = 0
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            if !gate.isRunning, outcome.status == "ok" || outcome.interrupted {
                // The person took over while this step was under way: its effect is honestly unknown.
                outcome.status = "unknown"
                outcome.effect = nil
                outcome.stop = nil
            }
            var entry: JSONObject = ["i": n, "status": outcome.status, "ms": ms]
            if let effect = outcome.effect { entry["effect"] = effect }
            results[index] = entry
            var finished: JSONObject = ["kind": "step.finished", "plan_id": planId, "step": n, "do": verb, "status": outcome.status, "ms": ms]
            if let effect = outcome.effect { finished["effect"] = effect }
            sink?.event(finished)
            if outcome.status == "ok", outcome.effect == "confirmed", let frame {
                show(.running, intent: intent, step: "Step \(n)/\(steps.count) · \(label(step, name))", target: frame, ripple: verb == "press", backTo: backTo)
            }
            if outcome.status == "unknown" {
                cursor += 1
                continue
            }
            if let reason = outcome.stop {
                stop = (outcome.status == "not_run" ? "stopped" : "stopped", reason, outcome.detail, [])
                if reason == "secure_field" || reason == "secure_input" { handback = true }
                break
            }
            if let expect = step["expect"] as? JSONObject, let failed = check(expect, node: node, bound: bound) {
                results[index] = ["i": n, "status": "failed", "ms": ms]
                stop = ("stopped", "expect_failed", failed, [])
                break
            }
            if step["expect"] == nil, modalCount(bound) > sheetsBefore {
                stop = ("stopped", "dialog", nil, [])
                cursor += 1
                break
            }
            cursor += 1
        }

        // Finish: the honest result, with fresh refs where the agent needs them.
        let final: (status: String, reason: String)
        if gate.isStopped, stop == nil || stop?.reason == "stopped_by_user" {
            let byYou = gate.current == .stoppedByYou
            let why = gate.lastReason
            final = byYou ? ("stopped_by_user", why == .accessibilityRevoked ? "accessibility_revoked" : "stopped_by_user") : ("stopped", "stopped")
        } else if let stop {
            final = (stop.status, stop.reason)
        } else {
            final = ("done", "")
        }
        var context = ""
        if let stop, final.reason == stop.reason {
            let intro = Self.reasonText[stop.reason] ?? "Stopped: \(stop.reason)."
            var parts = [stop.detail ?? "", intro]
            if !stop.candidates.isEmpty { parts.append(stop.candidates.joined(separator: "\n")) }
            else if intro.hasSuffix("Fresh refs:") || intro.hasSuffix("these refs:") {
                if !gone(bound) { parts.append(outline(bound, maxChars: 4800).text) }
            }
            context = parts.filter { !$0.isEmpty }.joined(separator: "\n")
        } else if final.status == "stopped_by_user" {
            context = final.reason == "accessibility_revoked" ? Self.reasonText["accessibility_revoked"]! : "The person stopped the plan. Nothing after that step ran."
        } else if final.status == "stopped" {
            context = "Stopped. Nothing after that step ran."
        } else if !gone(bound), plan.string("finish") == "look" {
            context = outline(bound, maxChars: 4800).text
        } else if !gone(bound), plan.string("finish") == "diff" {
            let now = outline(bound, maxChars: 6000).text
            let strip: (Substring) -> String = { $0.replacingOccurrences(of: #"\[g\d+:(f\d+:)?e\d+\]"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces) }
            let seen = Set(before.split(separator: "\n").map(strip))
            let added = now.split(separator: "\n").enumerated().filter { $0.offset > 0 && !seen.contains(strip($0.element)) }.map { String($0.element) }
            context = added.isEmpty ? "No visible change in the outline." : "Changed in the window:\n" + added.prefix(40).joined(separator: "\n")
        }
        Self.onOwner(bound.pid) { settle.end() }
        if final.status == "done" {
            show(.done, intent: "Done", step: "\(steps.count) step\(steps.count == 1 ? "" : "s")", backTo: backTo)
        } else if handback {
            show(.handback, intent: "Your turn", step: "Foveo does not type passwords.", backTo: backTo)
        } else {
            let text = (Self.reasonText[final.reason] ?? "").replacingOccurrences(of: " Fresh refs:", with: "").replacingOccurrences(of: " Use one of these refs:", with: "")
            show(.stopped, intent: final.status == "stopped_by_user" ? "Stopped" : "Stopped · Your turn", step: text, backTo: backTo)
        }
        DispatchQueue.main.async { [weak self] in self?.hud?.hide(after: backTo == nil ? 2.2 : 8) }
        return finish(final.status, final.reason, context: context)
    }

    /// AX frames are top-left origin; windows are placed bottom-left. Same display arrangement.
    static func cocoa(_ frame: CGRect) -> CGRect {
        let height = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: frame.minX, y: height - frame.maxY, width: frame.width, height: frame.height)
    }

    private func gone(_ bound: Bound) -> Bool { Self.onOwner(bound.pid) { HandsAX.isGone(bound.window) } }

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

    private func check(_ expect: JSONObject, node: HandsNode?, bound: Bound) -> String? {
        Self.onOwner(bound.pid) { checkNow(expect, node: node, bound: bound) }
    }

    private func checkNow(_ expect: JSONObject, node: HandsNode?, bound: Bound) -> String? {
        if let visible = expect["visible"] as? JSONObject, !present(visible, bound) { return "Expected a matching control to be visible." }
        if let gone = expect["gone"] as? JSONObject, present(gone, bound) { return "Expected a matching control to be gone." }
        if let text = expect["text"] as? String {
            let want = text.lowercased()
            var found = false
            HandsAX.walk(bound.window, budget: 0.4) { node, _, _ in
                if node.name.lowercased().contains(want) || (node.valueText?.lowercased().contains(want) ?? false) { found = true }
                return !found
            }
            if !found { return "The window does not show that text." }
        }
        if let url = expect["url"] as? String {
            let document = HandsAX.string(bound.window, "AXDocument") ?? (HandsAX.attribute(bound.window, "AXURL") as? URL)?.absoluteString ?? ""
            if !document.contains(url) { return "The window's document is not at that address." }
        }
        if let value = expect["value"] as? String {
            let current = node.flatMap { HandsAX.node($0.element)?.valueText } ?? ""
            if current != value { return "The value is \(current.count) characters, not the expected \(value.count)." }
        }
        return nil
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

    private func perform(_ step: JSONObject, node: HandsNode?, bound: Bound, pace: String, settle: HandsSettle, backTo: inout String?) -> Outcome {
        let settleTime = pace == "fast" ? 0.06 : 0.12
        let verb = step.string("do")
        if let node, !node.enabled, ["press", "fill", "type", "select", "toggle", "key"].contains(verb) {
            return Outcome(status: "failed", stop: "disabled")
        }
        switch verb {
        case "press":
            guard let node else { return Outcome(status: "failed", stop: "not_found") }
            if actions(node.element).contains(kAXPressAction as String) {
                guard axDone(AXUIElementPerformAction(node.element, kAXPressAction as CFString)) else { return Outcome(status: "failed", stop: "step_failed") }
                settle.wait(quiet: settleTime)
                return Outcome(effect: settle.changed || HandsAX.isGone(node.element) ? "confirmed" : "unverified")
            }
            return click(node, bound: bound, settle: settle, quiet: settleTime, backTo: &backTo)
        case "fill":
            guard let node else { return Outcome(status: "failed", stop: "not_found") }
            let text = step.string("text")
            guard ["textbox", "searchbox", "combobox"].contains(node.role) || settable(node.element, kAXValueAttribute) else {
                return Outcome(status: "failed", stop: "not_editable")
            }
            if settable(node.element, kAXValueAttribute) {
                guard axDone(AXUIElementSetAttributeValue(node.element, kAXValueAttribute as CFString, text as CFString)) else {
                    return Outcome(status: "failed", stop: "step_failed")
                }
                settle.wait(quiet: settleTime)
                let now = HandsAX.node(node.element)?.valueText
                return Outcome(effect: now == text ? "confirmed" : "unverified")
            }
            AXUIElementSetAttributeValue(node.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            if settable(node.element, kAXSelectedTextRangeAttribute) {
                var range = CFRange(location: 0, length: (node.valueText ?? "").utf16.count)
                if let value = AXValueCreate(.cfRange, &range) {
                    AXUIElementSetAttributeValue(node.element, kAXSelectedTextRangeAttribute as CFString, value)
                }
            }
            return insert(text, into: node.element, bound: bound, settle: settle, quiet: settleTime, replacing: true)
        case "type":
            let text = step.string("text")
            var element = node?.element
            if let element { AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) }
            else {
                let app = AXUIElementCreateApplication(bound.pid)
                HandsAX.setTimeout(app)
                element = HandsAX.attribute(app, kAXFocusedUIElementAttribute).map { $0 as! AXUIElement }
            }
            guard let element else { return Outcome(status: "failed", stop: "not_editable") }
            if HandsAX.node(element)?.secure == true { return Outcome(status: "not_run", stop: "secure_field") }
            return insert(text, into: element, bound: bound, settle: settle, quiet: settleTime, replacing: false)
        case "key":
            guard let (code, flags) = HandsSynthetic.parse(step.string("key")) else { return Outcome(status: "failed", stop: "step_failed") }
            if let node { AXUIElementSetAttributeValue(node.element, kAXFocusedAttribute as CFString, kCFBooleanTrue) }
            let app = AXUIElementCreateApplication(bound.pid)
            HandsAX.setTimeout(app)
            if let focused = HandsAX.attribute(app, kAXFocusedUIElementAttribute), HandsAX.node(focused as! AXUIElement)?.secure == true {
                return Outcome(status: "not_run", stop: "secure_field")
            }
            guard liveInput, AXIsProcessTrusted() else { return Outcome(status: "failed", stop: "needs_accessibility") }
            if let down = synthetic.key(code, down: true, flags: flags) { synthetic.post(down, pid: bound.pid) }
            // A press already sent gets its release, whatever happens in between.
            if let up = synthetic.key(code, down: false, flags: flags) { synthetic.post(up, pid: bound.pid) }
            settle.wait(quiet: settleTime)
            return Outcome(effect: settle.changed ? "confirmed" : "unverified", interrupted: !gate.isRunning)
        case "select":
            guard let node else { return Outcome(status: "failed", stop: "not_found") }
            return select(step.string("option"), in: node, bound: bound, settle: settle, quiet: settleTime)
        case "toggle":
            guard let node else { return Outcome(status: "failed", stop: "not_found") }
            let on = step["on"] as? Bool ?? true
            guard let before = node.checked else { return Outcome(status: "failed", stop: "not_toggle") }
            if before == on { return Outcome(effect: "confirmed") }
            if node.role == "radio", !on { return Outcome(status: "failed", stop: "not_toggle", detail: "A radio button is turned off by choosing another one.") }
            guard axDone(AXUIElementPerformAction(node.element, kAXPressAction as CFString)) else { return Outcome(status: "failed", stop: "step_failed") }
            settle.wait(quiet: settleTime)
            let after = HandsAX.node(node.element)?.checked
            return after == on ? Outcome(effect: "confirmed") : Outcome(effect: "noop", stop: "noop")
        case "scroll":
            if let node, step["by"] == nil {
                if actions(node.element).contains("AXScrollToVisible") {
                    _ = AXUIElementPerformAction(node.element, "AXScrollToVisible" as CFString)
                    settle.wait(quiet: settleTime)
                }
                return Outcome(effect: "confirmed")
            }
            return scroll(step.string("by"), in: node?.element ?? bound.window, settle: settle, quiet: settleTime)
        case "hover":
            guard let node, let frame = node.frame else { return Outcome(status: "failed", stop: "not_found") }
            guard liveInput, AXIsProcessTrusted(), let move = synthetic.move(to: CGPoint(x: frame.midX, y: frame.midY)) else {
                return Outcome(status: "failed", stop: "needs_accessibility")
            }
            synthetic.post(move)
            gate.anchor(CGPoint(x: frame.midX, y: frame.midY))
            settle.wait(quiet: settleTime)
            return Outcome(effect: "unverified")
        case "focus":
            guard let node else { return Outcome(status: "failed", stop: "not_found") }
            if node.secure { return Outcome(status: "not_run", stop: "secure_field") }
            AXUIElementSetAttributeValue(node.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            settle.wait(quiet: settleTime)
            return Outcome(effect: HandsAX.node(node.element)?.focused == true ? "confirmed" : "unverified")
        case "wait":
            let limit = Double(min(step["ms"] as? Int ?? 10_000, 10_000)) / 1000
            let end = Date().addingTimeInterval(limit)
            let until = step["until"] as? JSONObject, gone = step["gone"] as? JSONObject
            while Date() < end {
                guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
                if let until, present(until, bound) { return Outcome(effect: "confirmed") }
                if let gone, !present(gone, bound) { return Outcome(effect: "confirmed") }
                Thread.sleep(forTimeInterval: until == nil && gone == nil ? 0.02 : 0.1)
            }
            return until == nil && gone == nil ? Outcome(effect: "confirmed") : Outcome(status: "failed", stop: "wait_timeout")
        case "assert":
            if let failed = check(step["expect"] as? JSONObject ?? [:], node: node, bound: bound) {
                return Outcome(status: "failed", stop: "assert_failed", detail: failed)
            }
            return Outcome(effect: "confirmed")
        default:
            return Outcome(status: "failed", stop: "not_supported")
        }
    }

    /// Text in through Accessibility when the field takes it, else chunked unicode key events posted to the
    /// app (no activation). Never the clipboard.
    private func insert(_ text: String, into element: AXUIElement, bound: Bound, settle: HandsSettle, quiet: TimeInterval, replacing: Bool) -> Outcome {
        let before = HandsAX.node(element)?.valueText ?? ""
        if settable(element, kAXSelectedTextAttribute) {
            if axDone(AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)) {
                settle.wait(quiet: quiet)
                let after = HandsAX.node(element)?.valueText ?? ""
                if replacing ? after == text : (after.contains(text) && after != before) { return Outcome(effect: "confirmed") }
            }
        }
        guard liveInput, AXIsProcessTrusted() else { return Outcome(status: "failed", stop: "not_editable") }
        if HandsGuard.secureInputOn { return Outcome(status: "not_run", stop: "secure_input") }
        for chunk in HandsSynthetic.chunks(text) {
            guard gate.isRunning else { return Outcome(status: "unknown", interrupted: true) }
            if let down = synthetic.unicode(chunk, down: true) { synthetic.post(down, pid: bound.pid) }
            if let up = synthetic.unicode(chunk, down: false) { synthetic.post(up, pid: bound.pid) }
            Thread.sleep(forTimeInterval: 0.008)
        }
        settle.wait(quiet: quiet)
        let after = HandsAX.node(element)?.valueText ?? ""
        return Outcome(effect: after.contains(text) ? "confirmed" : "unverified")
    }

    /// A control that ignores AXPress: a real click, announced, from the pointer the person can see.
    /// Move, check the gate, down, up (the release always follows a press already sent).
    private func click(_ node: HandsNode, bound: Bound, settle: HandsSettle, quiet: TimeInterval, backTo: inout String?) -> Outcome {
        guard let frame = node.frame, liveInput, AXIsProcessTrusted() else { return Outcome(status: "failed", stop: "needs_accessibility") }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != bound.pid, let app = NSRunningApplication(processIdentifier: bound.pid) {
            backTo = front?.localizedName
            app.activate()
            AXUIElementPerformAction(bound.window, kAXRaiseAction as CFString)
            show(.running, intent: "Using the pointer", step: "Clicking \"\(HandsAX.clean(node.name, 40))\" in \(bound.app)",
                 target: Self.cocoa(frame), backTo: backTo, pointer: "Foveo is using the pointer")
            Thread.sleep(forTimeInterval: 0.25)
        }
        guard gate.isRunning, let move = synthetic.move(to: point) else { return Outcome(status: "not_run", interrupted: true) }
        synthetic.post(move)
        gate.anchor(point)
        Thread.sleep(forTimeInterval: 0.03)
        guard gate.isRunning, let down = synthetic.mouse(.leftMouseDown, at: point) else { return Outcome(status: "not_run", interrupted: true) }
        synthetic.post(down)
        Thread.sleep(forTimeInterval: 0.03)
        if let up = synthetic.mouse(.leftMouseUp, at: point) { synthetic.post(up) }
        settle.wait(quiet: quiet)
        return Outcome(effect: settle.changed ? "confirmed" : "unverified", interrupted: !gate.isRunning)
    }

    private func select(_ option: String, in node: HandsNode, bound: Bound, settle: HandsSettle, quiet: TimeInterval) -> Outcome {
        let want = HandsAX.clean(option).lowercased()
        func matches(_ text: String) -> Bool { text.lowercased() == want }
        if node.axRole == "AXComboBox", settable(node.element, kAXValueAttribute) {
            AXUIElementSetAttributeValue(node.element, kAXValueAttribute as CFString, option as CFString)
            settle.wait(quiet: quiet)
            return HandsAX.node(node.element)?.valueText == option ? Outcome(effect: "confirmed") : Outcome(effect: "noop", stop: "noop")
        }
        if node.axRole == "AXPopUpButton" {
            if (node.valueText ?? "").lowercased() == want { return Outcome(effect: "confirmed") }
            // AXShowMenu (or AXPress) opens the menu without moving the pointer. A timer in every run-loop
            // mode then finds and presses the item: it fires inside the menu's own tracking loop too, which is
            // where an open menu in Foveo's own process keeps this thread.
            let opener = actions(node.element).contains(kAXShowMenuAction as String) ? kAXShowMenuAction : kAXPressAction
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
            return (HandsAX.node(node.element)?.valueText ?? "").lowercased() == want ? Outcome(effect: "confirmed") : Outcome(effect: "noop", stop: "noop")
        }
        // A group of radio buttons, a list, table or outline: choose the matching child.
        var target: HandsNode?
        HandsAX.walk(node.element, budget: 0.3) { child, depth, _ in
            guard depth > 0 else { return true }
            if ["radio", "row", "cell", "menuitem", "tab"].contains(child.role), matches(child.name) || matches(child.valueText ?? "") { target = child }
            return target == nil
        }
        guard let target else { return Outcome(status: "failed", stop: "not_found", detail: "No option named \"\(HandsAX.clean(option, 40))\".") }
        if target.role == "row" || target.role == "cell", settable(target.element, kAXSelectedAttribute) {
            AXUIElementSetAttributeValue(target.element, kAXSelectedAttribute as CFString, kCFBooleanTrue)
        } else {
            _ = AXUIElementPerformAction(target.element, kAXPressAction as CFString)
        }
        settle.wait(quiet: quiet)
        let after = HandsAX.node(target.element)
        let chosen = after?.checked == true || (HandsAX.attribute(target.element, kAXSelectedAttribute) as? Bool) == true
        return chosen ? Outcome(effect: "confirmed") : Outcome(effect: settle.changed ? "confirmed" : "noop", stop: settle.changed ? nil : "noop")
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
        return Outcome(effect: "confirmed")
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
        if observer == nil {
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
