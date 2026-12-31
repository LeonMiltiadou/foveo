import AppKit
import ApplicationServices

/// Hands on this Mac, wired together. Off by default: until the person turns Hands on in Settings nothing
/// here asks for a permission, starts a tap, registers a shortcut or offers a tool. It only reads
/// `~/.foveo/hands.json` (a stat, cached) to notice that it was turned on.
///
/// When Foveo owns the hub port, `/v1/hands/*` is served in-process by `HandsHub` and the Mac executor
/// attaches to it directly. When the Node daemon owns the port, the app is a Mac executor over the
/// 25-second HTTP long-poll channel, like the Chrome extension is for tabs.
@MainActor
final class HandsService {
    static let shared = HandsService()

    let policy: HandsPolicyStore
    let executor: HandsMacExecutor
    let hud = HandsHUD()
    /// The session bar's one source of truth: the executor reports to it, the HUD draws it.
    let session = HandsSession()
    private var activationObserver: NSObjectProtocol?
    private var awayObservers = [NSObjectProtocol]()
    private(set) var hub: HandsHub?
    private var remote: HandsRemoteExecutor?
    private var localSink: HandsLocalSink?
    /// The Settings rehearsal borrows the executor while it runs.
    private(set) lazy var rehearsal = HandsRehearsal(executor: executor)
    private var timer: Timer?
    private var started = false
    private var lastEnabled = false
    /// The loopback hub agents on this Mac connect to. Not stored at init: `LocalInbox.shared` reads `HandsService.shared`.
    lazy var inbox: LocalInbox = .shared
    /// Where Eyes sends captures. Hands never changes it.
    var eyesAddress: @MainActor () -> String = { BridgeSettings.address }
    /// Starting the loopback hub for Hands, while Eyes is paired to another machine.
    private(set) var loopbackStart: Task<Void, Never>?
    private var lastNodeCheck = Date.distantPast

    init(directory: URL = LocalInboxStore.directory, liveInput: Bool? = nil) {
        let liveInput = liveInput ?? (!Outside.isInert && !AppIdentity.current.isDev)
        policy = HandsPolicyStore(directory: directory)
        executor = HandsMacExecutor(liveInput: liveInput)
        executor.setPolicy(policy)
        let executor = executor
        let policy = policy
        executor.session = session
        session.presenter = hud
        session.emit = { executor.sessionChanged($0) }
        session.onIdleEnd = { executor.endSoon(by: .idle) }
        session.idleEndMinutes = { policy.policy["idle_end_minutes"] as? Int ?? 10 }
        hud.onFrame = { executor.gate.setPill($0) }
        hud.actions = HandsPillActions(
            pause: { executor.pausePressed() },
            resume: { executor.resumePressed() },
            resumeWithNote: { executor.resumePressed(note: $0) },
            stop: { executor.stopPressed() },
            stopWithNote: { executor.stopPressed(note: $0) },
            end: { executor.endPressed() },
            answer: { executor.answerPressed($0, question: $1, note: $2) },
            sendNote: { executor.sendNotePressed($0) },
            back: { executor.backPressed() },
            holdNewPlans: { executor.holdNewPlans($0) },
            showTucked: { executor.showTucked() },
            jumpToWindow: { executor.jumpToWindowPressed() },
            toggleDrawer: { [weak session] in session?.report(.toggleDrawer) },
            closeDrawer: { [weak session] in session?.report(.setDrawer(false)) },
            hover: { [weak session] in session?.report(.hover($0)) }
        )
    }

    var enabled: Bool { policy.enabled }
    /// Live reactive Hands session snapshot for SwiftUI surfaces (Menu Bar popover, Studio → Hands).
    var sessionSnapshot: HandsSessionSnapshot { session.snapshot }
    /// Asks nothing: `AXIsProcessTrusted` never shows a prompt. Tests that only exercise the hub stub it.
    var accessibilityCheck: @MainActor () -> Bool = { AXIsProcessTrusted() }
    var accessibilityGranted: Bool { accessibilityCheck() }
    /// The windows to leave out of Foveo's own captures.
    var windowNumbers: [Int] { hud.windowNumbers }

    /// Launch: watch the policy. Does nothing else while Hands is off.
    func start() {
        guard !started, Outside.allows("hands") else { return }
        started = true
        // The person bringing an app forward themselves makes its windows theirs: never tucked away. Foveo's own
        // activations (within half a second) and a plan's own work do not count.
        let executor = executor
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let sinceFoveo = HandsClockNs.now() - HandsSynthetic.lastActivation.value
            guard sinceFoveo > 500_000_000, !executor.isBusy || executor.gate.recentInput || !executor.gate.isRunning else { return }
            executor.desktop.adopt(pid: app.processIdentifier)
        }
        // Asleep, locked or another person's turn at the Mac: nobody is watching the agent, so it stops until Resume.
        let workspace = NSWorkspace.shared.notificationCenter
        for (center, name, why) in [(workspace, NSWorkspace.willSleepNotification, HandsGate.Reason.sleep),
                                    (workspace, NSWorkspace.sessionDidResignActiveNotification, .lock),
                                    (DistributedNotificationCenter.default() as NotificationCenter, Notification.Name("com.apple.screenIsLocked"), .lock)] {
            awayObservers.append(center.addObserver(forName: name, object: nil, queue: nil) { _ in
                if why == .sleep { executor.asleep.value = 1 }
                executor.gate.take(why)
            })
        }
        awayObservers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { _ in executor.asleep.value = 0 })
        refresh()
        let timer = Timer(timeInterval: 2, repeats: true) { _ in MainActor.assumeIsolated { HandsService.shared.refresh() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Foveo owns the hub: serve `/v1/hands/*` and the `hands_*` tools from it.
    func install(on localHub: LocalHub) {
        let hub = HandsHub(directory: localHub.store.directory, store: localHub.store)
        self.hub = hub
        localHub.install(hub)
        stopRemote()
        refresh()
    }

    /// Eyes is paired to another machine (a Remote Machine Hub), so the loopback hub is Hands' alone.
    var eyesIsRemote: Bool { eyesAddress() != BridgeSettings.defaultURL }

    enum LoopbackAction: Equatable { case none, start, stop }

    /// What the loopback hub needs while Eyes is remote: running while Hands is on, stopped while it is off.
    /// While Eyes uses this Mac, Eyes owns the hub and Hands never starts or stops it.
    static func loopbackAction(eyesIsRemote: Bool, enabled: Bool, running: Bool) -> LoopbackAction {
        guard eyesIsRemote else { return .none }
        if enabled, !running { return .start }
        if !enabled, running { return .stop }
        return .none
    }

    func hubStopped() {
        hub?.attach(nil)
        hub = nil
    }

    /// Brings the loopback hub and the executor in line with the policy and the permission.
    func refresh() {
        let enabled = policy.enabled
        // Turning Hands off ends the session, as the person.
        if lastEnabled, !enabled {
            executor.gate.stop(byYou: false, .agent)
            executor.endSoon(by: .handsOff)
        }
        lastEnabled = enabled
        hub?.checkTools()
        // Joined to the Node daemon: look again now and then, and take the port over if it has gone.
        let recheckNode = inbox.isNodeOwned && Date().timeIntervalSince(lastNodeCheck) > 10
        switch Self.loopbackAction(eyesIsRemote: eyesIsRemote, enabled: enabled, running: inbox.isRunning && !recheckNode) {
        case .start where loopbackStart == nil:
            lastNodeCheck = Date()
            let inbox = inbox
            loopbackStart = Task { [weak self] in
                _ = try? await inbox.ready()
                self?.loopbackStart = nil
            }
        case .stop:
            loopbackStart?.cancel()
            loopbackStart = nil
            inbox.stop()
        default: break
        }
        let ready = enabled && accessibilityGranted
        if let hub {
            executor.setChromeHands { [weak hub] in (hub?.connectedExecutors(surface: "browser") ?? 0) > 0 }
            if ready {
                let joined = localSink?.hub !== hub
                if joined { localSink = HandsLocalSink(hub: hub) }
                if !rehearsal.isRunning { executor.sink = localSink }
                hub.attach(executor)
                if joined { executor.announceSession() }
            } else {
                hub.attach(nil)
            }
        } else if ready, inbox.isNodeOwned {
            if remote == nil {
                let remote = HandsRemoteExecutor(executor: executor, base: URL(string: BridgeSettings.defaultURL)!, policy: policy)
                executor.setChromeHands { [weak remote] in remote?.chromeConnected ?? false }
                self.remote = remote
                executor.sink = remote
                remote.start()
            }
        } else {
            stopRemote()
        }
    }

    private func stopRemote() {
        remote?.stop()
        remote = nil
    }

    /// Whether Foveo for Chrome is connected as a browser executor, from whichever hub owns the port.
    func chromeConnected() async -> Bool? {
        if let hub { return hub.connectedExecutors(surface: "browser") > 0 }
        return await remote?.browserExecutors().map { $0 > 0 }
    }

    /// Turns Hands on or off for every client on this Mac (writes `~/.foveo/hands.json`).
    func setEnabled(_ on: Bool) throws {
        _ = try policy.write(["enabled": on], store: LocalInboxStore(directory: policy.directory))
        DiagnosticLog.info("hands", "enabled.changed", ["enabled": .bool(on)])
        refresh()
        NotificationCenter.default.post(name: .foveoSettingsChanged, object: nil)
    }

    /// The Accessibility pane, where the person adds Foveo. Never the system prompt.
    func openAccessibilitySettings() {
        guard Outside.allows("system-settings"),
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }
}

/// Answers from the in-process executor straight into the in-process hub.
final class HandsLocalSink: HandsExecutorSink, @unchecked Sendable {
    private(set) weak var hub: HandsHub?
    init(hub: HandsHub) { self.hub = hub }
    func result(_ body: JSONObject) { hub?.localResult(body) }
    @discardableResult func event(_ body: JSONObject) -> Bool {
        hub?.localEvent(body)
        return hub != nil
    }
}

/// The Mac executor over HTTP, for when the Node daemon owns the hub port. It mints its own short-lived
/// `hands:executor` token (replacing the one from its last launch), long-polls for commands, and posts
/// results, events and its window list back.
final class HandsRemoteExecutor: HandsExecutorSink, @unchecked Sendable {
    static let label = "Foveo for Mac"
    private let executor: HandsMacExecutor
    private let base: URL
    private let policy: HandsPolicyStore
    private let session: URLSession
    private let lock = NSLock()
    private var token: String?
    private var running = false
    private var lastTargets = ""
    private var task: Task<Void, Never>?
    private var watcher: Task<Void, Never>?
    private var browsers = 0

    /// Whether the Node hub had a browser executor at the last look (refreshed with each poll, and every second
    /// while a plan runs, since a poll can stay parked for a long time).
    var chromeConnected: Bool { lock.withLock { browsers > 0 } }

    init(executor: HandsMacExecutor, base: URL, policy: HandsPolicyStore) {
        self.executor = executor
        self.base = base
        self.policy = policy
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 35
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }

    func start() {
        lock.withLock { running = true }
        DiagnosticLog.info("hands", "remote.started", ["host": .string(DiagnosticFileLogger.safeHost(from: base) ?? "unknown")])
        task = Task.detached(priority: .utility) { [weak self] in await self?.loop() }
        watcher = Task.detached(priority: .utility) { [weak self] in await self?.watchBrowsers() }
    }

    /// While a plan runs, Chrome connecting to Foveo puts its windows off limits within a second. An unread
    /// answer counts as connected.
    private func watchBrowsers() async {
        while isRunning, !Task.isCancelled {
            if executor.isBusy {
                let count = await browserExecutors()
                lock.withLock { browsers = count ?? 1 }
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    /// Stops polling and cancels what is in flight. The session itself is invalidated only on deinit: a late
    /// result or event (the session bar keeps reporting) must never start a task on an invalidated session,
    /// which raises an uncaught exception.
    func stop() {
        let wasRunning = lock.withLock { () -> Bool in
            let prev = running
            running = false
            return prev
        }
        if wasRunning {
            DiagnosticLog.info("hands", "remote.stopped")
        }
        task?.cancel()
        watcher?.cancel()
        session.getAllTasks { $0.forEach { $0.cancel() } }
    }

    deinit { session.invalidateAndCancel() }

    private var isRunning: Bool { lock.withLock { running } }

    private func mint() throws -> String {
        let made = try HandsTokens(policy: policy, store: LocalInboxStore(directory: policy.directory))
            .create(scopes: ["hands:executor", "hands:read"], ttlMs: 7 * 24 * 3_600_000, label: Self.label, surface: "mac", replacing: true)
        let token = made.string("token")
        lock.withLock { self.token = token }
        return token
    }

    private func request(_ path: String, method: String = "GET", body: JSONObject? = nil) throws -> URLRequest {
        guard isRunning else { throw CancellationError() }
        let token = try lock.withLock({ self.token }) ?? mint()
        var request = URLRequest(url: base.appendingPathComponent(path))
        if path.contains("?") { request = URLRequest(url: URL(string: base.absoluteString + path)!) }
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    private func loop() async {
        var failures = 0, announced = false
        while isRunning, !Task.isCancelled {
            if let count = await browserExecutors() { lock.withLock { browsers = count } }
            await sendTargets()
            if failures > 0 { announced = false }
            do {
                let label = Self.label.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "Foveo"
                let (data, response) = try await session.data(for: try request("/v1/hands/executor/poll?surface=mac&label=\(label)"))
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 401 {
                    lock.withLock { token = nil }
                    DiagnosticLog.warn("hands", "remote.unauthorized", ["status": .int(status)])
                }
                // The hub takes events once this poll has introduced the Mac to it, a restarted hub included.
                if [200, 204].contains(status), !announced {
                    announced = true
                    DiagnosticLog.info("hands", "remote.connected")
                    executor.announceSession()
                }
                if status == 204 { failures = 0; continue }
                guard status == 200, let command = try JSONSerialization.jsonObject(with: data) as? JSONObject else {
                    if failures == 0 {
                        DiagnosticLog.warn("hands", "remote.poll_error", ["status": .int(status)])
                    }
                    failures += 1
                    try? await Task.sleep(nanoseconds: UInt64(min(failures, 10)) * 500_000_000)
                    continue
                }
                failures = 0
                // Who drives Chrome is read again as the command lands; unread, Chrome counts as driven by
                // Foveo's extension, so its windows stay off limits here.
                // A stop never waits on that read.
                if command.string("kind") != "stop" {
                    let count = await browserExecutors()
                    lock.withLock { browsers = count ?? 1 }
                }
                executor.receive(command)
            } catch {
                if failures == 0, !(error is CancellationError) {
                    DiagnosticLog.warn("hands", "remote.poll_error", ["reason": .string("network_error")])
                }
                failures += 1
                try? await Task.sleep(nanoseconds: UInt64(min(failures, 10)) * 500_000_000)
            }
        }
    }

    private func sendTargets() async {
        let targets = executor.targets()
        let key = (try? JSONSerialization.data(withJSONObject: targets, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        guard key != lock.withLock({ lastTargets }) else { return }
        if await post("event", ["kind": "targets", "targets": targets]) { lock.withLock { lastTargets = key } }
    }

    @discardableResult
    private func post(_ route: String, _ body: JSONObject) async -> Bool {
        guard let request = try? request("/v1/hands/executor/\(route)", method: "POST", body: body),
              let (_, response) = try? await session.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    /// Browser executors connected to the Node hub, for Settings.
    func browserExecutors() async -> Int? {
        guard let request = try? request("/v1/hands/status"), let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let body = try? JSONSerialization.jsonObject(with: data) as? JSONObject,
              let browser = (body["surfaces"] as? JSONObject)?["browser"] as? JSONObject else { return nil }
        return browser["executors"] as? Int
    }

    /// Results and events go out one at a time, in order: step.started never lands after step.finished.
    private let outbox = DispatchQueue(label: "foveo.hands.remote.outbox")

    /// Only idempotent progress/status events are retried; decision requests and results are sent once.
    private static let retryableEvents: Set<String> = [
        "step.started", "step.finished", "plan.resumed", "human.took_over", "targets", "session.state",
    ]

    private func enqueue(_ route: String, _ body: JSONObject) {
        let attempts = route == "event" && Self.retryableEvents.contains(body.string("kind")) ? 3 : 1
        outbox.async { [weak self] in
            guard let self else { return }
            let done = DispatchSemaphore(value: 0)
            let deadline = Date().addingTimeInterval(10)
            let task = Task.detached {
                defer { done.signal() }
                for attempt in 0..<attempts {
                    guard !Task.isCancelled, Date() < deadline else { break }
                    if await self.post(route, body) { break }
                    guard attempt + 1 < attempts, !Task.isCancelled, self.isRunning, Date() < deadline else { break }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            if done.wait(timeout: .now() + 10) == .timedOut {
                task.cancel()
            }
        }
    }

    func result(_ body: JSONObject) { enqueue("result", body) }

    @discardableResult func event(_ body: JSONObject) -> Bool {
        enqueue("event", body)
        return true
    }
}
