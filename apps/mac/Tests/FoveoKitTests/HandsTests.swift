import AppKit
import Carbon
import Testing
@testable import FoveoKit

/// A hub with Hands installed, in a temporary folder.
struct HandsTestHub {
    let inbox: TestInbox
    let hands: HandsHub

    init() async throws {
        inbox = try await TestInbox()
        hands = HandsHub(directory: inbox.hub.store.directory, store: inbox.hub.store)
        inbox.hub.install(hands)
    }

    func policy(_ patch: JSONObject) throws {
        _ = try hands.policy.write(patch, store: inbox.hub.store)
    }

    func toolNames() async throws -> [String] {
        let list = try await inbox.rpc("tools/list")
        return (list["tools"] as? [JSONObject] ?? []).map { $0.string("name") }
    }

    func stop() {
        hands.attach(nil)
        inbox.hub.stop()
    }
}

@MainActor
struct HandsTests {
    init() { Outside.makeInert() }

    // MARK: Off by default

    @Test(.timeLimit(.minutes(1))) func handsIsOffUntilTurnedOn() async throws {
        let hub = try await HandsTestHub()
        defer { hub.stop() }
        // No hands.json: Hands is off, no tools, and nothing runs.
        #expect(try await hub.toolNames() == ["get_pins", "resolve_pins", "clear_pins", "pair_device"])
        let status = try await hub.inbox.call("v1/hands/status")
        #expect(status["enabled"] as? Bool == false)
        let mac = try #require((status["surfaces"] as? JSONObject)?["mac"] as? JSONObject)
        #expect(mac["available"] as? Bool == false)
        let refused = try await hub.inbox.call("v1/hands/plans", ["intent": "Try", "steps": [["do": "wait", "ms": 10]]], status: 403)
        #expect(refused.string("error") == "hands_off")
        #expect(!FileManager.default.fileExists(atPath: hub.hands.policy.directory.appendingPathComponent("hands.json").path))

        // Upgrade through the real policy store and keep all restrictions on write.
        let legacy = try JSONSerialization.data(withJSONObject: ["pace": "calm", "deny_apps": ["Sample"]] as JSONObject)
        try legacy.write(to: hub.hands.policy.file)
        try hub.policy(["enabled": true])
        #expect(hub.hands.policy.policy["deny_apps"] as? [String] == ["Sample"])
        #expect(hub.hands.policy.policy["pace"] == nil)
        #expect(try await hub.toolNames() == ["get_pins", "resolve_pins", "clear_pins", "pair_device",
                                              "hands_status", "hands_look", "hands_run", "hands_stop", "hands_end_session"])
        // Driver-only: Hands works for the person's own driver, but no MCP agent sees the tools.
        try hub.policy(["clients": "driver-only"])
        #expect(try await hub.toolNames() == ["get_pins", "resolve_pins", "clear_pins", "pair_device"])
    }

    /// The same script runs against the Node daemon in tests/e2e: both hubs keep one contract.
    @Test(.timeLimit(.minutes(2))) func swiftHubKeepsTheSharedHandsContract() async throws {
        let hub = try await HandsTestHub()
        defer { hub.stop() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", DevApp.root.appendingPathComponent("../../scripts/hands-hub-contract.mjs").standardizedFileURL.path,
                             hub.inbox.url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                             hub.inbox.client.token, hub.inbox.hub.store.directory.path]
        process.environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        #expect(process.terminationStatus == 0, "\(text)")
        #expect(text.contains("{\"ok\":true}"))
        let activity = HandsSettingsSnapshot.activity(from: hub.hands.policy.recent(limit: 10_000), limit: 500)
        #expect(activity.contains { $0.outcome == "Result unconfirmed" })
    }

    /// When another hub owns the port, the app joins it as a Mac executor over the HTTP long-poll channel,
    /// with its own short-lived executor token. Checked here against the Swift hub's identical routes.
    @Test(.timeLimit(.minutes(1))) func macJoinsAnotherHubOverLongPoll() async throws {
        let hub = try await HandsTestHub()
        defer { hub.stop() }
        try hub.policy(["enabled": true])
        let executor = HandsMacExecutor(liveInput: false)
        let remote = HandsRemoteExecutor(executor: executor, base: hub.inbox.url, policy: hub.hands.policy)
        executor.sink = remote
        remote.start()
        defer { remote.stop() }
        // Generous: the whole suite runs in parallel, and the executor's loop runs at utility priority.
        let deadline = Date().addingTimeInterval(30)
        var mac: JSONObject = [:]
        while Date() < deadline {
            let status = try await hub.inbox.call("v1/hands/status")
            mac = (status["surfaces"] as? JSONObject)?["mac"] as? JSONObject ?? [:]
            if mac["executors"] as? Int == 1 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(mac["available"] as? Bool == true, "\(mac)")
        let status = try await hub.inbox.call("v1/hands/status")
        let executors = status["executors"] as? [JSONObject] ?? []
        #expect(executors.contains { $0.string("label") == "Foveo for Mac" && $0.string("surface") == "mac" })
        // Its token is scoped to executing and reading, and a relaunch replaces it rather than piling up.
        let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: hub.hands.policy.tokensFile)) as? [JSONObject] ?? []
        #expect(stored.filter { $0.string("label") == "Foveo for Mac" }.count == 1)
        #expect(Set(stored.first?["scopes"] as? [String] ?? []) == ["hands:executor", "hands:read"])
    }

    // MARK: Foveo for Chrome's Connect button

    /// One raw request to the test hub, with exactly the headers given.
    private func send(_ hub: HandsTestHub, _ path: String, method: String = "POST", body: JSONObject? = nil,
                      headers: [String: String] = [:]) async throws -> (Int, JSONObject) {
        var request = URLRequest(url: try #require(URL(string: path, relativeTo: hub.inbox.url)), timeoutInterval: 30)
        request.httpMethod = method
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await BridgeClient.session.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data) as? JSONObject) ?? [:]
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, json)
    }

    @Test(.timeLimit(.minutes(1))) func enrollmentKeepsPolicyWhenTokenStorageIsUnreadable() async throws {
        let hub = try await HandsTestHub()
        defer { hub.stop() }
        let policy = hub.hands.policy
        let previous = String(repeating: "a", count: 32)
        let next = String(repeating: "b", count: 32)
        let origin = "chrome-extension://\(next)"
        try hub.policy(["enabled": false, "pinnedExtensionId": previous])
        let original = try Data(contentsOf: policy.file)
        func unavailable() async throws {
            let result = try await hub.inbox.call("v1/hands/executor/enroll", [:], status: 503, origin: origin)
            #expect(result.string("error") == "unavailable")
            let issued = result["token"] != nil
            #expect(!issued)
            let policyUnchanged = try Data(contentsOf: policy.file) == original
            #expect(policyUnchanged && !policy.enabled)
            #expect(HandsOrigin.pinnedExtensionID(in: policy.directory) == previous)
        }
        // A directory forces a real read error even for a privileged runner.
        try FileManager.default.createDirectory(at: policy.tokensFile, withIntermediateDirectories: true)
        try await unavailable()
        try FileManager.default.removeItem(at: policy.tokensFile)
        for invalid in [Data("{".utf8), Data("[{}]".utf8)] {
            try PrivateFile.write(invalid, to: policy.tokensFile)
            try await unavailable()
            let recordsUnchanged = try Data(contentsOf: policy.tokensFile) == invalid
            #expect(recordsUnchanged)
        }
        try FileManager.default.removeItem(at: policy.tokensFile)
        // Fail each publication separately. The prior browser can still
        // authenticate after either failure. Never print tokens or records.
        let token = try hub.hands.tokens.create(scopes: [HubScope.handsExecutor.rawValue], ttlMs: 60_000,
                                                label: HandsHub.chromeLabel).string("token")
        let records = try Data(contentsOf: policy.tokensFile)
        for file in [policy.file, policy.tokensFile] {
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file.path)
            defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path) }
            try await unavailable()
            let intact = try Data(contentsOf: policy.tokensFile) == records
            let authenticated = try hub.hands.tokens.authenticate(token) != nil
            #expect(intact && authenticated)
        }
        let connected = try await hub.inbox.call("v1/hands/executor/enroll", [:], status: 201, origin: origin)
        let revoked = try hub.hands.tokens.authenticate(token) == nil
        #expect(revoked)
        #expect(connected.string("extension_id") == next)
        #expect(policy.enabled && HandsOrigin.pinnedExtensionID(in: policy.directory) == next)
    }

    /// Studio → Hands' Connect mints a one-time loopback link on this Mac's hub and opens it in the default browser.
    /// The extension spends it for an executor token only, so its Eyes pairing (here, a paired device) is untouched,
    /// and the row turns Connected once the browser is listening.
    @Test(.timeLimit(.minutes(1))) func chromeConnectLinksHandsWithoutTouchingEyes() async throws {
        let hub = try await HandsTestHub()
        defer { hub.stop() }
        try hub.policy(["enabled": true])
        let extensionId = String(repeating: "kochcebefccjhhmn", count: 2)
        let extensionOrigin = "chrome-extension://\(extensionId)"

        // The browser's Eyes pairing: a device token with Eyes only, the way pairing always hands out.
        let created = try await hub.inbox.call("pair/create", [:], status: 201)
        let (paired, eyes) = try await send(hub, "pair/redeem", body: ["nonce": created.string("nonce")],
                                            headers: ["Origin": extensionOrigin])
        #expect(paired == 200)
        let eyesToken = eyes.string("token")
        #expect(try await hub.inbox.acceptsDeviceToken(eyesToken))
        // A paired device can mint Eyes links but never a Hands link: only the person's admin token can.
        let (refused, _) = try await send(hub, "pair/create", body: ["mode": "hands"], headers: ["X-Foveo-Token": eyesToken])
        #expect(refused == 403)

        let (direct, denial) = try await send(hub, "v1/hands/executor/enroll", body: [:],
                                              headers: ["Origin": extensionOrigin, "Authorization": "Bearer \(eyesToken)"])
        #expect(direct == 403 && denial.string("error") == "scope")
        #expect(HandsOrigin.pinnedExtensionID(in: hub.inbox.hub.store.directory) == nil)

        // The button, with the real hub minting and the browser captured instead of opened.
        let model = HandsSettingsModel(snapshot: HandsSettingsSnapshot(enabled: true, accessibility: true, chrome: false))
        var opened: [URL] = []
        await model.connectChrome(mint: { try await hub.inbox.client.handsConnectURL() }, open: { opened.append($0); return true })
        let link = try #require(opened.first)
        #expect(opened.count == 1)
        #expect(link.scheme == "http" && link.host == "127.0.0.1" && link.port == hub.inbox.url.port)
        #expect(link.path == "/pair" && link.query == "mode=hands")
        #expect(model.chromeNote == "Finish in the browser tab that just opened. The link works for five minutes.")
        #expect(!model.chromeConnecting)

        // What the extension does with it: spend the code once, from its own origin, for an executor token.
        let nonce = try #require(link.fragment)
        let (enrolled, body) = try await send(hub, "v1/hands/executor/enroll", body: ["nonce": nonce], headers: ["Origin": extensionOrigin])
        #expect(enrolled == 201)
        let executorToken = body.string("token")
        #expect(executorToken.hasPrefix("fvh_"))
        #expect(HandsOrigin.pinnedExtensionID(in: hub.inbox.hub.store.directory) == extensionId)
        let (reused, reuse) = try await send(hub, "v1/hands/executor/enroll", body: ["nonce": nonce], headers: ["Origin": extensionOrigin])
        #expect(reused == 401 && reuse.string("error") == "link_expired")
        // The Eyes pairing still works, and the executor token cannot do Eyes.
        #expect(try await hub.inbox.acceptsDeviceToken(eyesToken))
        let (eyesWithExecutor, _) = try await send(hub, "health", method: "GET", headers: ["X-Foveo-Token": executorToken])
        #expect(eyesWithExecutor != 200)

        // The browser starts listening and the hub counts it, which is what turns the row to Connected.
        #expect(hub.hands.connectedExecutors(surface: "browser") == 0)
        let poll = Task {
            try await send(hub, "v1/hands/executor/poll?surface=browser&label=Foveo%20for%20Chrome", method: "GET",
                           headers: ["Authorization": "Bearer \(executorToken)", "Origin": extensionOrigin])
        }
        defer { poll.cancel() }
        let deadline = Date().addingTimeInterval(15)
        while hub.hands.connectedExecutors(surface: "browser") == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(hub.hands.connectedExecutors(surface: "browser") == 1)

        // A hub that cannot make a link says so plainly, and nothing opens.
        let failing = HandsSettingsModel(snapshot: HandsSettingsSnapshot(enabled: true, chrome: false))
        await failing.connectChrome(mint: { throw BridgeError.unreachable }, open: { opened.append($0); return true })
        #expect(opened.count == 1)
        #expect(failing.chromeNote == "Couldn’t make a Connect link. Check that Hands is on above, then try again.")
    }

    @Test func freshLaunchTouchesNothing() throws {
        // The launch step is inert in tests and off by default: no tap, no hot key, no executor, no prompt.
        let service = HandsService(directory: try TempFolder().url, liveInput: false)
        service.start()
        #expect(!service.enabled)
        #expect(!service.executor.takeover.isActive)
        #expect(Outside.blocked.contains("hands"))
        #expect(LaunchStep.touchesTheMac.contains(.hands))
        #expect(!LaunchStep.plan(dev: true).contains(.hands))
    }

    // MARK: Plan hash

    @Test func canonicalJSONMatchesJavaScript() {
        #expect([0.1, 1e-7, 123456789012345680000.0, 1e20, -5e-324, 0.000001234, 1.5e300].map { HandsCanonical.number(NSNumber(value: $0)) }
                == ["0.1", "1e-7", "123456789012345680000", "100000000000000000000", "-5e-324", "0.000001234", "1.5e+300"])
        let value: JSONObject = ["protocol": "x", "b": [1, 2.5, -0.000001, 1e21, true, NSNull()] as [Any],
                                 "é": "line\n\"q\" \u{2028} 😀", "a": ["z": 1, "B": 2]]
        let text = HandsCanonical.encode(value)
        #expect(text == "{\"a\":{\"B\":2,\"z\":1},\"b\":[1,2.5,-0.000001,1e+21,true,null],\"protocol\":\"x\",\"é\":\"line\\n\\\"q\\\" \u{2028} 😀\"}")
        #expect(HandsCanonical.sha256(text) == "sha256:380d99f8a1fcaf6a8f7213258f6bbd9dddadd47a3fb0fcb83a223ff5ceeb2fe5")
    }

    @Test func validatorRejectsUnknownKeysAndFillsDefaults() throws {
        let run = try HandsValidator.object("RunInput", ["intent": "Save", "steps": [["do": "press", "target": ["ref": "g1:e2"]]]])
        #expect(run.string("mode") == "run")
        // No preference is needed from the caller.
        #expect(run["pace"] == nil)
        #expect(throws: HandsValidator.Failure.self) {
            try HandsValidator.object("RunInput", ["intent": "Save", "steps": [["do": "click"]]])
        }
        #expect(throws: HandsValidator.Failure.self) {
            try HandsValidator.object("RunInput", ["intent": "Save", "steps": [["do": "wait"]], "extra": 1])
        }
    }

    // MARK: Takeover gate and tagged input

    /// A pointer move as the tap sees it: a real hand's carries hardware deltas, a warped or system move none.
    private func move(_ x: Double, _ y: Double, by delta: (Double, Double) = (0, 0)) -> CGEvent {
        let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: .left)!
        event.setDoubleValueField(.mouseEventDeltaX, value: delta.0)
        event.setDoubleValueField(.mouseEventDeltaY, value: delta.1)
        return event
    }

    private func key(_ code: Int) -> CGEvent {
        CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true)!
    }

    private func scroll(at point: CGPoint) -> CGEvent {
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -12, wheel2: 0, wheel3: 0)!
        event.location = point
        return event
    }

    @Test func physicalInputPausesAndOnlyAPersonResumes() {
        let gate = HandsGate()
        gate.begin()
        gate.anchor(CGPoint(x: 100, y: 100))
        let start = HandsClockNs.now()
        // The cursor warped far away by the system (a window coming forward) carries no hardware motion.
        #expect(gate.observe(type: .mouseMoved, event: move(900, 700), now: start) == .ignored)
        // A hand resting on a trackpad drifts a few points: not a takeover.
        #expect(gate.observe(type: .mouseMoved, event: move(103, 100, by: (3, 0)), now: start) == .ignored)
        #expect(gate.observe(type: .mouseMoved, event: move(107, 100, by: (4, 0)), now: start + 30_000_000) == .ignored)
        #expect(gate.isRunning)
        // Slow drift never adds up: the window starts again after 120 ms.
        #expect(gate.observe(type: .mouseMoved, event: move(112, 100, by: (5, 0)), now: start + 300_000_000) == .ignored)
        #expect(gate.observe(type: .mouseMoved, event: move(117, 100, by: (5, 0)), now: start + 600_000_000) == .ignored)
        #expect(gate.isRunning)
        // 9 points of real travel inside 120 ms is a hand on the mouse.
        #expect(gate.observe(type: .mouseMoved, event: move(122, 100, by: (5, 0)), now: start + 1_000_000_000) == .ignored)
        #expect(gate.observe(type: .mouseMoved, event: move(126, 100, by: (4, 0)), now: start + 1_060_000_000) == .paused(.pointer))
        #expect(gate.current == .pausedByYou)
        // Nothing but Resume brings it back: more input, or the agent, never does.
        #expect(gate.observe(type: .mouseMoved, event: move(300, 300, by: (40, 40))) == .ignored)
        #expect(!gate.pauseByAgent())
        #expect(gate.current == .pausedByYou)
        #expect(gate.resume())
        #expect(gate.isRunning)

        // A mouse-down anywhere, and any key, stop the plan at once.
        let far = CGPoint(x: 3000, y: 2000)
        #expect(gate.observe(type: .leftMouseDown, event: CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: far, mouseButton: .left)!) == .paused(.click))
        #expect(gate.resume())
        #expect(gate.observe(type: .rightMouseDown, event: CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: far, mouseButton: .right)!) == .paused(.click))
        #expect(gate.resume())
        #expect(gate.observe(type: .keyDown, event: key(kVK_ANSI_A)) == .paused(.key))
        #expect(gate.resume())

        // Scrolling another app while Hands works in the background is not taking over; scrolling over the
        // plan's window, over the pill, or anywhere while Foveo's pointer is busy is.
        let window = CGRect(x: 0, y: 0, width: 800, height: 600)
        gate.setScrollZones([window])
        gate.backgroundWork(in: 8001)
        let other = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                            mouseCursorPosition: CGPoint(x: 1500, y: 300), mouseButton: .left)!
        other.setIntegerValueField(.eventTargetUnixProcessID, value: 8002)
        #expect(gate.observe(type: .leftMouseDown, event: other) == .ignored)
        #expect(gate.recentInput && gate.isRunning)
        let typing = key(kVK_ANSI_A)
        typing.setIntegerValueField(.eventTargetUnixProcessID, value: 8002)
        #expect(gate.observe(type: .keyDown, event: typing) == .ignored)
        typing.setIntegerValueField(.eventTargetUnixProcessID, value: 8001)
        #expect(gate.observe(type: .keyDown, event: typing) == .paused(.key))
        #expect(gate.resume())
        gate.pointerInFlight.value = 1
        #expect(gate.observe(type: .leftMouseDown, event: other) == .paused(.click))
        #expect(gate.resume())
        gate.pointerInFlight.value = 0
        gate.backgroundWork(in: nil)
        #expect(gate.observe(type: .scrollWheel, event: scroll(at: CGPoint(x: 1500, y: 300))) == .ignored)
        #expect(gate.isRunning)
        #expect(gate.observe(type: .scrollWheel, event: scroll(at: CGPoint(x: 400, y: 300))) == .paused(.scroll))
        #expect(gate.resume())
        gate.pointerInFlight.value = 1
        #expect(gate.observe(type: .scrollWheel, event: scroll(at: CGPoint(x: 1500, y: 300))) == .paused(.scroll))
        #expect(gate.resume())
        gate.pointerInFlight.value = 0

        // A click on the pill itself is a button press, not a takeover.
        gate.setPill(CGRect(x: 500, y: 0, width: 200, height: 50))
        let pill = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 600, y: 20), mouseButton: .left)!
        #expect(gate.observe(type: .leftMouseDown, event: pill) == .ignored)
        #expect(gate.observe(type: .scrollWheel, event: scroll(at: CGPoint(x: 600, y: 20))) == .paused(.scroll))
        gate.end()
        #expect(gate.observe(type: .mouseMoved, event: move(0, 0, by: (50, 50))) == .ignored)
    }

    @Test func escapeOncePausesTwiceStops() {
        let gate = HandsGate()
        gate.begin()
        let start = HandsClockNs.now()
        #expect(gate.observe(type: .keyDown, event: key(kVK_Escape), now: start) == .paused(.escape))
        #expect(gate.observe(type: .keyDown, event: key(kVK_Escape), now: start + 400_000_000) == .stopped)
        #expect(gate.current == .stoppedByYou)
        #expect(!gate.resume())

        gate.begin()
        #expect(gate.observe(type: .keyDown, event: key(kVK_Escape), now: start) == .paused(.escape))
        #expect(gate.resume())
        // Too slow for a double press: a second pause, not a stop.
        #expect(gate.observe(type: .keyDown, event: key(kVK_Escape), now: start + 700_000_000) == .paused(.escape))
    }

    @Test func onlyFreshTaggedEventsFromFoveoCountAsFoveos() throws {
        let synthetic = HandsSynthetic()
        #expect(HandsSynthetic.tag != 0)
        let ours = synthetic.stamp(try #require(synthetic.move(to: CGPoint(x: 10, y: 10))))
        let now = HandsClockNs.now()
        #expect(HandsSynthetic.isOurs(ours, now: now))
        // An app slow to deliver (a window's first event, late) still hands back Foveo's own event.
        #expect(HandsSynthetic.isOurs(ours, now: now + 700_000_000))
        #expect(!HandsSynthetic.isOurs(ours, now: now + 760_000_000))
        let physical = move(10, 10)
        #expect(!HandsSynthetic.isOurs(physical, now: now))
        let forged = move(10, 10)
        forged.setIntegerValueField(.eventSourceUserData, value: HandsSynthetic.tag &+ 1)
        #expect(!HandsSynthetic.isOurs(forged, now: now))
        // The right tag from another process is not Foveo's.
        let elsewhere = synthetic.stamp(try #require(synthetic.move(to: CGPoint(x: 10, y: 10))))
        elsewhere.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(getpid()) + 1)
        #expect(!HandsSynthetic.isOurs(elsewhere, now: HandsClockNs.now()))

        let gate = HandsGate()
        gate.begin()
        gate.anchor(.zero)
        let tagged = synthetic.stamp(try #require(synthetic.move(to: CGPoint(x: 400, y: 400))))
        tagged.setDoubleValueField(.mouseEventDeltaX, value: 400)
        #expect(gate.observe(type: .mouseMoved, event: tagged) == .ours)
        // Delivered 600 ms late, it is still Foveo's: no pause.
        #expect(gate.observe(type: .mouseMoved, event: tagged, now: HandsClockNs.now() + 600_000_000) == .ours)
        #expect(gate.isRunning)
    }

    @Test func pauseDebugSaysWhatPausedThePlan() throws {
        let gate = HandsGate()
        let lines = DebugLines()
        gate.setDebugLog { line in lines.append(line) }
        gate.begin()
        gate.anchor(.zero)
        let start = HandsClockNs.now()
        #expect(gate.observe(type: .mouseMoved, event: move(9, 0, by: (9, 0)), now: start) == .paused(.pointer))
        let until = Date().addingTimeInterval(5)
        while lines.all.isEmpty, Date() < until { Thread.sleep(forTimeInterval: 0.01) }
        let line = try #require(lines.all.first)
        #expect(line.string("kind") == "pause_debug")
        #expect(line["src_pid"] != nil && line["state_id"] != nil && line["ms_since_post"] != nil && line["ms_since_foveo_activation"] != nil)
        #expect(line["user_data_match"] as? Bool == false)
        #expect((line["deltas"] as? [Double]) == [9, 0])
        #expect(line["dist"] as? Double == 9)
    }

    @Test func typingChunksNeverSplitACharacter() throws {
        let text = "Hello 👋🏽 wörld " + String(repeating: "😀", count: 15) + " 🇬🇧 done"
        let chunks = HandsSynthetic.chunks(text)
        #expect(chunks.count == text.count && chunks.allSatisfy { !$0.isEmpty })
        for chunk in chunks {
            #expect(!UTF16.isTrailSurrogate(chunk.first!))
            #expect(!UTF16.isLeadSurrogate(chunk.last!))
        }
        #expect(String(utf16CodeUnits: chunks.flatMap { $0 }, count: chunks.flatMap { $0 }.count) == text)
        #expect(HandsSynthetic.parse("Meta+Shift+K")?.1 == [.maskCommand, .maskShift])
        #expect(HandsSynthetic.parse("Enter")?.0 == CGKeyCode(kVK_Return))
        #expect(HandsSynthetic.parse("Hyper+K") == nil)
        // Inspect both halves even on systems where the browser consumes a shortcut's key-up.
        let source = HandsSynthetic()
        for chord in ["Meta+a", "Control+k"] {
            let (code, flags) = try #require(HandsSynthetic.parse(chord))
            for down in [true, false] {
                let shortcut = try #require(source.key(code, down: down, flags: flags))
                #expect(shortcut.flags == flags)
            }
            let pointer = try #require(source.mouse(.leftMouseDown, at: .zero))
            #expect(pointer.flags.isEmpty)
            for down in [true, false] {
                let plain = try #require(source.unicode(Array("👩‍💻".utf16), down: down))
                #expect(plain.flags.isEmpty)
            }
        }
    }

    // MARK: Real Accessibility on a real native window

    @Test(.enabled(if: ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" &&
                       ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted"),
          .timeLimit(.minutes(1)), arguments: ["allow", "move", "replace", "redraw", "redraw-change", "label", "shift", "check", "picker",
                                             "form", "linked", "reveal", "reveal-hidden", "scroll-activity",
                                             "tab", "activity", "other", "minimized", "expire", "stop",
                                             "app", "app-activity", "app-other"])
    func clickTheQuestionOnARealForm(_ mode: String) async throws {
        let scenario = "question-" + mode
        let results = try await lab([scenario])
        let result = try #require(results[scenario])
        print("Form question", mode, result)
        try #require(result["tap"] as? Bool == true && result["reader"] as? Bool == true && result["away"] as? Bool == true)
        #expect(result["activity"] as? Bool == mode.hasSuffix("activity"))
        if mode.hasPrefix("app") { #expect(result["opened"] as? Int == (mode == "app" ? 1 : 0)) }
        if mode == "app" {
            #expect(result["untouched"] as? Bool == true)
            #expect(result["back"] as? Bool == true)
        } else if ["allow", "move", "replace", "redraw"].contains(mode) {
            if mode == "move" { #expect(result["moved"] as? Bool == true) }
            #expect(result["once"] as? Bool == true)
            #expect(result["back"] as? Bool == true)
            #expect(["confirmed", "unverified", "sent"].contains(result.string("effect")))
        } else {
            #expect(result["untouched"] as? Bool == true)
            #expect(result.string("effect").isEmpty)
            let reason = result.string("reason")
            switch mode {
            case "activity", "app-activity", "scroll-activity": #expect(reason == "input_during_approval")
            case "other", "app-other":
                #expect(reason == "approval_focus_changed")
                #expect(result["other"] as? Bool == true)
            case "tab":
                #expect(result.string("status") == "stopped")
                #expect(["target_changed", "approval_focus_changed"].contains(reason))
            case "minimized":
                #expect(reason == "approval_resume_failed")
                #expect(result["back"] as? Bool == true && result["minimized"] as? Bool == true)
            case "expire": #expect(reason == "timeout")
            case "stop": #expect(reason == "stopped_by_user")
            default: #expect(reason == "target_changed")
            }
        }
    }

    /// Runs the sample-form scenarios in the `foveo-hands-lab` host: a launched app, which is what macOS
    /// needs before it serves a process's own Accessibility tree. One line of JSON per scenario.
    private func lab(_ scenarios: [String] = []) async throws -> [String: JSONObject] {
        let process = Process()
        process.executableURL = DevApp.root.appendingPathComponent(".build/debug/foveo-hands-lab")
        process.arguments = scenarios
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        // Waiting happens off the main actor: these tests are main-actor, and a blocking read here would
        // hold every other test behind the host for as long as it runs.
        let reader = output.fileHandleForReading
        let data: Data = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let data = reader.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: data)
            }
        }
        var results = [String: JSONObject]()
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            if let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? JSONObject { results[json.string("scenario")] = json }
        }
        // Surface the watchdog's scenario and event trail before checking
        // individual results. An aborted host cannot report subsequent cases.
        let trail = results.compactMap { name, result in
            (result["trail"] as? String).map { "\(name) \(result.string("error")) \($0)" }
        }.joined(separator: "\n")
        try #require(process.terminationStatus == 0, "\(trail)")
        return results
    }

    // The lab can observe counters and edited contents outside the executor.
    // They cannot turn a dispatch-only receipt into evidence available to Hands.
    private func hasUncertainEffect(_ run: JSONObject, _ key: String) -> Bool {
        (run[key] as? [String] ?? []).contains { $0 == "sent" || $0 == "unverified" }
    }

    @Test(.enabled(if: VisibleScreenTests.enabled, VisibleScreenTests.reason), .timeLimit(.minutes(2))) func plansOnANativeWindowThroughRealAccessibility() async throws {
        let results = try await lab()

        // Eight steps, one call: fill, fill, choose, tick, press, wait, check, focus. No clipboard at all.
        let eight = try #require(results["eight"])
        #expect(eight.string("status") == "done", "\(eight)")
        #expect(eight["steps"] as? [String] == Array(repeating: "ok", count: 8))
        #expect(eight.string("name") == "Ada Lovelace")
        #expect(eight.string("email") == "ada@example.com")
        #expect(eight.string("plan") == "Pro")
        #expect(eight["subscribed"] as? Bool == true)
        #expect(eight["saves"] as? Int == 1)
        #expect(eight["clipboard_unchanged"] as? Bool == true)
        #expect(eight["finished_events"] as? Int == 8)

        // Look gives generation refs; a ref works while its control is there and goes stale after.
        let look = try #require(results["look"])
        let outline = look.string("outline")
        #expect(outline.contains("button \"Save\" [g1:e"), "\(outline)")
        #expect(outline.contains("textbox \"Name\""))
        #expect(outline.contains("secure field"))
        #expect(look["window"] as? Int == look["lab_window"] as? Int)
        #expect(look.string("pressed") == "done")
        #expect(look["saves_after_press"] as? Int == 1)
        #expect(look.string("stale_status") == "stopped")
        #expect(look.string("stale_reason") == "stale_ref")
        #expect(look["saves_after_stale"] as? Int == 1)

        // Password fields, ambiguity, and Foveo's own windows.
        let guards = try #require(results["guards"])
        #expect(guards.string("secure_reason") == "secure_field")
        #expect(guards["password_empty"] as? Bool == true)
        #expect(guards.string("cleanup_state") == "paused")
        #expect(guards.string("held_reason") == "paused_by_user")
        #expect(guards.string("ambiguous_reason") == "ambiguous_target")
        #expect(guards.string("ambiguous_context").contains("[g"))
        #expect(guards["own_listed"] as? Bool == false)
        #expect(guards.string("own_status") == "denied")
        #expect(guards.string("own_reason") == "foveo_ui")
        #expect(guards["saves"] as? Int == 0)

        // A takeover pauses before the next step and only Resume carries on.
        let takeover = try #require(results["takeover"])
        #expect(takeover["paused"] as? Bool == true, "\(takeover)")
        #expect(takeover["saves_while_paused"] as? Int == 0)
        #expect(takeover["took_over_event"] as? Bool == true)
        #expect(takeover.string("status") == "done")
        #expect(takeover["saves"] as? Int == 1)
        #expect(takeover["resumed_event"] as? Bool == true)

        // Stop: nothing after it runs.
        let stop = try #require(results["stop"])
        #expect(stop.string("status") == "stopped_by_user")
        #expect(stop["steps"] as? [String] == ["ok", "not_run", "not_run"])
        #expect(stop["saves"] as? Int == 0)

        // One MCP call to the Swift hub runs the whole plan; typed text is logged only as its length.
        let mcp = try #require(results["mcp"])
        #expect(mcp.string("status") == "done", "\(mcp)")
        #expect(mcp["saves"] as? Int == 1)
        #expect(mcp.string("name") == "Ada")
        #expect(mcp["logged_finish"] as? Bool == true)
        #expect(mcp["log_has_text"] as? Bool == false)

        // A plan on "mac": nothing needing a window runs before an open, and after it the plan acts in the
        // window that came forward, which its first step reports.
        let open = try #require(results["open"])
        #expect(open.string("none_status") == "stopped", "\(open)")
        #expect(open.string("none_reason") == "no_window")
        #expect(open.string("status") == "unconfirmed" && hasUncertainEffect(open, "effects"), "\(open)")
        #expect(open["steps"] as? [String] == ["ok", "ok", "ok"])
        #expect(open.string("target") == "window:\(open["lab_window"] as? Int ?? -1)")
        #expect(open["opened"] as? Int == 1)
        #expect(open.string("name") == "Ada")
        #expect(open["saves"] as? Int == 1)
    }

    @Test(.enabled(if: VisibleScreenTests.enabled, VisibleScreenTests.reason), .timeLimit(.minutes(1)))
    func paintedButtonsAndLateReceipts() async throws {
        let results = try await lab(["visual-receipts"])
        let run = try #require(results["visual-receipts"])
        #expect(run["error"] == nil, "\(run)")
        #expect(run["count"] as? Int == 1 && run.string("ack") == "done", "\(run)")
        #expect(run.string("noise") == "unconfirmed", "\(run)")
        for key in ["ref", "scale1", "scale2", "safe", "removed", "parent", "delta"] {
            #expect(run[key] as? Bool == true, "\(key) in \(run)")
        }
    }

    /// Studio > Hands > Try it on a sample, in its own host so it runs beside the other lab test.
    @Test(.enabled(if: VisibleScreenTests.enabled, VisibleScreenTests.reason), .timeLimit(.minutes(2))) func tryItOnASampleFillsTheWholeForm() async throws {
        let results = try await lab(HandsLabHarness.rehearsalScenarios)
        // Started the way the button starts it, with the window only just on screen: the whole form is
        // filled and saved (it used to end at once, "window closed").
        let rehearsal = try #require(results["rehearsal"])
        #expect(rehearsal.string("status") == "done", "\(rehearsal)")
        #expect(rehearsal.string("message") == "Done. That is all a plan looks like.")
        #expect(rehearsal.string("name") == "Ada Lovelace")
        #expect(rehearsal.string("email") == "ada@example.com")
        #expect(rehearsal.string("plan") == "Pro")
        #expect(rehearsal["subscribed"] as? Bool == true)
        #expect(rehearsal["saves"] as? Int == 1)

        // Without Accessibility it says so plainly and opens nothing.
        let untrusted = try #require(results["rehearsal-untrusted"])
        #expect(untrusted.string("reason") == "needs_accessibility")
        #expect(untrusted.string("message").contains("Accessibility"))
        #expect(untrusted["opened_window"] as? Bool == false)
    }

    /// Mac Hands in third-party apps, on a real window in the lab host: palettes, sheets, icon-only
    /// buttons, a control the app rebuilds, Return, and the window picture.
    @Test(.enabled(if: VisibleScreenTests.enabled, VisibleScreenTests.reason), .timeLimit(.minutes(2))) func macHandsReliabilityOnARealWindow() async throws {
        let results = try await lab(HandsLabHarness.reliabilityScenarios)
        let run = try #require(results["reliability"])
        #expect(run["error"] == nil, "\(run)")
        // Status offers the board with its size, never its floating palette.
        #expect(run["lab_listed"] as? Bool == true, "\(run)")
        #expect(run["palette_listed"] as? Bool == false)
        #expect(run["lab_width"] as? Int == run["window_width"] as? Int)
        // The look gives the size, the palette as its own section, and the tooltip as the icon button's name.
        let outline = run.string("outline")
        #expect(run["look_width"] as? Int == run["window_width"] as? Int, "\(run)")
        #expect((run["look_height"] as? Int ?? 0) > 0)
        #expect(outline.split(separator: "\n").first?.hasSuffix(" pt") == true, "\(outline)")
        #expect(outline.contains("palette \"Tools\""), "\(outline)")
        #expect(outline.contains("button \"Pen\" [g"), "\(outline)")
        #expect(run.string("palette_toggle") == "done" && run["snap_on"] as? Bool == true, "\(run)")
        #expect(run["background_input"] as? Bool == true && run["background_changed"] as? Bool == true, "\(run)")
        #expect(run.string("background_toggle") == "done", "\(run)")
        #expect(outline.contains("\nwindow content\n"), "\(outline)")
        // The window's close button has no title: its subrole names it.
        #expect(outline.lowercased().contains("button \"close"), "\(outline)")
        // A ref still works after the app rebuilt that button.
        #expect(run.string("rebuilt_status") == "done", "\(run)")
        #expect(run["saves_after_rebuilt"] as? Int == 1)
        // A sheet shows first, apart from the window behind it.
        let sheet = run.string("sheet_outline")
        let sheetAt = sheet.range(of: "sheet")?.lowerBound, contentAt = sheet.range(of: "window content")?.lowerBound
        #expect(sheetAt != nil && contentAt != nil && sheetAt! < contentAt!, "\(sheet)")
        #expect(sheet.contains("button \"Continue\""), "\(sheet)")
        #expect(run.string("sheet_choice") == "done" && run.string("spacing") == "Wide", "\(run)")
        #expect(run["document_untouched"] as? Bool == true, "\(run)")
        // The sheet's own window number is never offered as a window.
        #expect(run["sheet_window_listed"] as? Bool == false, "\(run.string("sheet_debug"))")
        // Refs a run hands back work in the very next run, with no look in between, inside the sheet too.
        #expect(!run.string("finish_look_ref").isEmpty, "\(run)")
        #expect(run.string("finish_ref_status") == "unconfirmed" && hasUncertainEffect(run, "finish_ref_effects"), "\(run)")
        // A ref no look ever gave is unknown, not stale.
        #expect(run.string("stale_reason") == "unknown_ref", "\(run)")
        #expect(!run.string("fresh_ref").isEmpty, "\(run)")
        #expect(run.string("fresh_ref_status") == "unconfirmed" && hasUncertainEffect(run, "fresh_ref_effects"), "\(run)")
        // Return in an ordinary field never asks; with Send as the default button it asks and says why.
        #expect(run["plain_asks"] as? Int == 0, "\(run)")
        #expect(run.string("plain_reason") != "denied")
        #expect(run["send_step"] as? Int == 2, "\(run)")
        #expect(run.string("send_why").contains("\"Send\""), "\(run)")
        #expect(run.string("send_what").contains("Enter"))
        #expect(run["send_steps"] as? [String] == ["ok", "not_run"], "\(run)")
        #expect(run["saves_after_send"] as? Int == 1)
        #expect(run["incomplete_refused"] as? Bool == true, "\(run)")
        // The picture: with Screen Recording, the password field is black; without it, a note says what to do.
        #expect(run["payment_hidden"] as? Bool == true)
        if run["picture_screen_recording"] as? Bool == true {
            #expect(run["picture"] as? Bool == true, "\(run)")
            // -1 means the sample missed the picture: never taken for a black mask.
            let brightness = run["password_brightness"] as? Int ?? -1
            #expect(brightness >= 0 && brightness < 40, "\(run)")
            #expect((0..<40).contains(run["payment_brightness"] as? Int ?? -1))
        } else {
            #expect(run["picture"] as? Bool == false)
            #expect(run.string("picture_note").contains("Screen Recording"), "\(run)")
        }
    }

    /// The audit on a real window in the lab host: live text, long values, one focus, tiles, a button that
    /// takes itself away, honest previews, unknown and stale refs, a dialog that hands over to a new window,
    /// and an open context menu read and guarded alike in the preview and the run.
    @Test(.enabled(if: VisibleScreenTests.enabled, VisibleScreenTests.reason), .timeLimit(.minutes(2))) func macHandsAuditOnARealWindow() async throws {
        let results = try await lab(HandsLabHarness.auditScenarios)
        let run = try #require(results["audit"])
        #expect(run["error"] == nil, "\(run)")
        // Static text is in a compact look, with its value, and a change to it shows in the finish diff.
        #expect(run.string("status_line").hasPrefix("  text \"Status\"") || run.string("status_line").contains("text \"Status\""), "\(run.string("outline"))")
        #expect(run.string("status_line").contains("value=\"Not saved yet\""), "\(run.string("status_line"))")
        #expect(run.string("diff_context").contains("Saved"), "\(run.string("diff_context"))")
        #expect(run["first_save_count"] as? Int == 1)
        #expect(run["save_counts"] as? [Int] == [2, 3])
        #expect(run["save_messages"] as? [String] == ["Saved for Ada", "Saved for Grace"])
        // Long values are cut at 200 and marked; detail full shows them whole.
        #expect(run["name_line_truncated"] as? Bool == true, "\(run)")
        #expect(run["look_truncated"] as? Bool == true)
        #expect(run["full_has_whole"] as? Bool == true)
        // Never more than one focused line, and only the control that has focus.
        let focused = run["focused_lines"] as? [String] ?? []
        #expect(focused.count <= 1 && focused.allSatisfy { $0.contains("\"Email\"") }, "\(focused)")
        // A tile reported as disabled still presses; a disabled button does not.
        #expect(run.string("tile_status") == "unconfirmed" && hasUncertainEffect(run, "tile_effects") && run["tile_presses"] as? Int == 1, "\(run)")
        #expect(run.string("tile_readback") == "done" && run.string("tile_evidence") == "value_changed", "\(run)")
        #expect(run["tile_total"] as? Int == 2, "\(run)")
        #expect(run.string("disabled_reason") == "disabled")
        // A button that takes itself away is a verified press.
        #expect(run.string("vanish_status") == "done" && run.string("vanish_effect") == "confirmed", "\(run)")
        #expect(run["vanish_pressed"] as? Int == 1)
        // Preview: Save gets its real tier, Nowhere is missing.
        #expect(run["preview_tiers"] as? [String] == ["write", "unknown", "write"], "\(run)")
        #expect(run["preview_missing"] as? [Bool] == [false, true, false])
        #expect((run["preview_names"] as? [String])?.first == "Save")
        // Unknown and stale refs are told apart.
        #expect(run.string("unknown_reason") == "unknown_ref", "\(run)")
        #expect(run.string("stale_reason") == "stale_ref", "\(run)")
        // The dialog hands over to the new window and the plan carries on there.
        #expect(run.string("rebind_status") == "done", "\(run)")
        #expect(run.string("rebind_target") == run.string("document_window"))
        #expect(run.string("document_name") == "Ada")
        // A ref from the first window is stale in the second, as `within` and as a look's scope.
        #expect(run.string("cross_within") == "stale_ref", "\(run)")
        #expect(run.string("cross_scope") == "stale_ref", "\(run)")
        #expect(run["cross_saved"] as? Bool == false)

        let menu = try #require(results["audit-menu"])
        #expect(menu["error"] == nil, "\(menu)")
        #expect(menu["menu_items"] as? [String] == ["Copy", "Delete", ""], "\(menu)")
        // The open menu comes first in the look, with its items.
        let outline = menu.string("outline")
        #expect(outline.contains("menu (open on top"), "\(outline)")
        #expect(outline.contains("menuitem \"Delete\""), "\(outline)")
        // A point on Delete, or on an item that says nothing, asks first in the preview and the run alike.
        let tiers = menu["preview_tiers"] as? [String] ?? []
        #expect(tiers.count == 3 && tiers[0] == "submit" && tiers[1] == "submit", "\(menu)")
        if menu.string("hit_role") == "AXMenuItem" {
            // Where the system can say what is under the point, it names Delete and lets Copy through.
            #expect((menu["preview_names"] as? [String])?.first == "Delete", "\(menu)")
            #expect(tiers[2] == "write", "\(menu)")
        }
        #expect(menu["run_asked"] as? Int == 1, "\(menu)")
        #expect(menu.string("run_status") == "denied", "\(menu)")
        #expect(menu["deletes"] as? Int == 0)
        // An item pressed by name, as a menuitem.
        #expect(menu.string("copy_status") == "unconfirmed" && hasUncertainEffect(menu, "copy_effects"), "\(menu)")
        #expect(menu["copies"] as? Int == 1)
    }

    @Test(.enabled(if: VisibleScreenTests.enabled, VisibleScreenTests.reason), .timeLimit(.minutes(2)))
    func returnsToTheExactWindowForReadingAndApproval() async throws {
        let results = try await lab(["handback"])
        let run = try #require(results["handback"])
        #expect(run["error"] == nil, "\(run)")
        #expect(run.string("background_status") == "done", "\(run)")
        #expect(run["background_front"] as? Bool == true && run["background_values"] as? Bool == true, "\(run)")
        #expect(run.string("blocked") == "background_unavailable")
        let receipts = try #require(run["background_steps"] as? [JSONObject])
        #expect(receipts.map { $0.string("route") } == ["ax_value", "ax_action"])
        #expect(receipts.map { $0.string("evidence") } == ["value_changed", "checked_changed"], "\(run)")
        #expect(run["allow_work"] as? Bool == true && run["switch_work"] as? Bool == true, "\(run)")
        #expect(run["allow_ask"] as? Bool == true && run["allow_front"] as? Bool == true, "\(run)")
        #expect(run.string("allow_status") == "done" && run["allow_selection"] as? Int == 4, "\(run)")
        #expect(run["allow_returned"] as? Bool == true && run["work_only"] as? Bool == true, "\(run)")
        #expect(run["switch_ask"] as? Bool == true && run["switch_front"] as? Bool == true, "\(run)")
        #expect(run.string("switch_reason") == "approval_focus_changed" && run["switch_selection"] as? Int == 0, "\(run)")
        #expect(run["allow_plan_returned"] as? Bool == true)
        #expect(run.string("allow_plan_return_reason").isEmpty)
        #expect(run["switch_plan_returned"] as? Bool == false)
        #expect(!run.string("switch_plan_return_reason").isEmpty)
        #expect(run["switch_returned"] as? Bool == false, "\(run)")
        #expect(!run.string("switch_return_reason").isEmpty)
        #expect(run["panel_in_front"] as? Bool == true, "\(run)")
        #expect(run["document"] as? Bool == true && run["after_open"] as? Bool == true, "\(run)")
        #expect(run["lost"] as? Bool == false && run["no_substitute"] as? Bool == true, "\(run)")
        #expect(!run.string("lost_return_reason").isEmpty)
        #expect(run.string("modal_status") == "done" && run.string("modal").isEmpty && run.string("modal_target").hasPrefix("window:"), "\(run)")
    }

    /// The session on real windows in the lab host: the desktop stays within its budget and swaps cleanly, a
    /// window a plan closes on purpose is a clean ok, and the bar always glides out of a pointer step's way.
    @Test(.enabled(if: VisibleScreenTests.enabled, VisibleScreenTests.reason), .timeLimit(.minutes(2))) func macHandsSessionOnRealWindows() async throws {
        let results = try await lab(HandsLabHarness.sessionScenarios)

        let desktop = try #require(results["desktop"])
        #expect(desktop["error"] == nil, "\(desktop)")
        #expect(desktop.string("first_status") == "done", "\(desktop)")
        #expect(desktop["minimized_after_first"] as? [Bool] == [true, false, false], "\(desktop)")
        #expect(desktop.string("parked_listed") == "minimized" && desktop.string("parked_agent") == "opened", "\(desktop)")
        #expect((desktop["parked_events"] as? Int ?? 0) >= 1, "\(desktop)")
        #expect(desktop.string("second_status") == "done", "\(desktop)")
        #expect(desktop["minimized_after_second"] as? [Bool] == [false, true, false], "\(desktop)")
        #expect(desktop["visible"] as? Int == 2, "\(desktop)")
        #expect(desktop["reused"] as? Bool == true, "\(desktop)")
        #expect(desktop["clean"] as? Bool == true && desktop["hidden"] as? Int == 2, "\(desktop)")

        let close = try #require(results["close"])
        #expect(close["error"] == nil, "\(close)")
        let key = close["key_step"] as? JSONObject ?? [:]
        #expect(key.string("status") == "ok" && key.string("effect") == "confirmed" && key.string("evidence") == "window_closed", "\(close)")
        #expect(key["closed"] as? Bool == true, "\(close)")
        // The next step needed a window: none, so the plan says so.
        #expect(close.string("key_reason") == "no_window", "\(close)")
        #expect(close["key_window_open"] as? Bool == false && close["key_listed"] as? Bool == false, "\(close)")
        let button = close["button_step"] as? JSONObject ?? [:]
        #expect(close.string("button_status") == "done" && button["closed"] as? Bool == true, "\(close)")
        #expect(close["button_window_open"] as? Bool == false, "\(close)")

        let dodge = try #require(results["pill-dodge"])
        #expect(dodge["error"] == nil, "\(dodge)")
        #expect(dodge.string("click_step_reason") != "occluded" && dodge.string("click_reason") != "occluded", "\(dodge)")
        #expect(dodge.string("click_status") == "unconfirmed" && dodge.string("click_effect") == "sent", "\(dodge)")
        #expect(dodge["bar_clear_after"] as? Bool == true, "\(dodge)")
        #expect(dodge.string("resize_pause") == "window_resized", "\(dodge)")
        #expect(dodge.string("resize_approval") == "window_resized", "\(dodge)")
        #expect(dodge["resize_events"] as? Int == 0, "\(dodge)")
        if dodge["bar_over_window_before"] as? Bool == true {
            #expect(dodge["look_overlays"] as? [String] == ["foveo_pill"], "\(dodge)")
        }
    }

    /// What a look shows and a plan names on real windows in the lab host: line breaks kept, an unnamed field by
    /// its value, empty rows folded, select_text then a key it allows, space image on a window wider than the
    /// picture, a window partly off its display pictured clipped, and a url check that waits for a late address.
    @Test(.enabled(if: VisibleScreenTests.enabled, VisibleScreenTests.reason), .timeLimit(.minutes(2))) func macHandsLookQualityOnARealWindow() async throws {
        let results = try await lab(HandsLabHarness.lookScenarios)

        let look = try #require(results["look-quality"])
        #expect(look["error"] == nil, "\(look)")
        #expect(look["joiner_kept"] as? Bool == true, "\(look)")
        #expect(look["newline_kept"] as? Bool == true, "\(look)")
        #expect(look["rows_folded"] as? Bool == true, "\(look)")
        #expect((look["row_lines"] as? Int ?? 99) <= 2, "\(look)")
        #expect(look.string("value_status") == "done" && look.string("value_field") == "Final subject", "\(look)")
        #expect(look.string("select_status") == "unconfirmed" && hasUncertainEffect(look, "select_effects"), "\(look)")
        #expect(look["select_steps"] as? [String] == ["ok", "ok"], "\(look)")
        #expect(look.string("select_evidence") == "selection_changed", "\(look)")
        #expect(look.string("select_text_after") == "Dear Sam,\nThanks again for . 👩‍💻", "\(look)")
        for key in ["empty_scope", "scoped_read", "interrupted_read", "ended_reads"] {
            #expect(look[key] as? Bool == true, "\(key) did not preserve the read boundary")
        }
        for key in ["early_pixels", "scoped_preview", "new_generation"] { #expect(look[key] as? Bool == true, "\(look)") }
        if look["screen_recording"] as? Bool == true {
            #expect(look["proof_point"] as? Bool == true && look["invalid_stroke"] as? Bool == true, "\(look)")
            let wide = look["wide_meta"] as? JSONObject ?? [:]
            let pixels = wide["image_pixels"] as? JSONObject ?? [:]
            #expect((pixels["w"] as? Double ?? 9999) <= 1568, "\(look)")
            #expect((wide["window_points"] as? JSONObject)?["w"] as? Double == 1600, "\(look)")
            #expect(look.string("image_click_status") == "unconfirmed" && look.string("image_click_effect") == "sent"
                    && look.string("image_click_hit") == "Far right", "\(look)")
            let clipped = look["clipped_meta"] as? JSONObject ?? [:]
            #expect(clipped["clipped"] as? Bool == false, "\(look)")
            let visible = clipped["visible_rect"] as? JSONObject ?? [:]
            #expect(abs((visible["width"] as? Double ?? 0) - (look["clipped_expected_width"] as? Double ?? -99)) < 4, "\(look)")
        }

        let web = try #require(results["web-url"])
        #expect(web["error"] == nil, "\(web)")
        #expect(web["web_found"] as? Bool == true, "\(web)")
        #expect(web.string("day_reason") == "fill_unverified" && web.string("day_scope") == "component_only", "\(web)")
        #expect(web["day_steps"] as? [String] == ["failed", "not_run"] && web["date_untouched"] as? Bool == true, "\(web)")
        for key in ["window", "crop", "proof"] { #expect(web[key] as? Bool == true, "\(web)") }
        #expect(web["frozen"] as? Int == 1 && web.string("stall") == "app_not_responding", "\(web)")
        #expect(web["thawed"] as? Bool == true && web.string("resume") == "done", "\(web)")
        // The address changed 0.7 s after the press: the inline expect waited for it and confirmed the press.
        #expect(web.string("url_status") == "done" && web["url_effects"] as? [String] == ["confirmed"], "\(web)")
        #expect((web["url_ms"] as? Int ?? 0) >= 600, "\(web)")
        #expect(web.string("never_status") == "stopped" && web.string("never_reason") == "assert_failed", "\(web)")
    }

    /// Safety on real windows in the lab host: a fill a page's script undoes is never ok, a menu over a
    /// transparent layer asks once before it opens or closes itself to ask and opens again on Allow, and keys,
    /// strokes and clicks report only what they can show.
    @Test(.enabled(if: VisibleScreenTests.enabled, VisibleScreenTests.reason), .timeLimit(.minutes(2))) func macHandsSafetyOnARealWindow() async throws {
        let results = try await lab(HandsLabHarness.safetyScenarios)

        let fill = try #require(results["safety-fill"])
        #expect(fill["error"] == nil, "\(fill)")
        // A native field reads back what was asked, and says what changed.
        #expect(fill.string("native_status") == "done" && fill.string("native_effect") == "confirmed", "\(fill)")
        #expect(fill.string("native_evidence") == "value_changed", "\(fill)")
        #expect(fill.string("native_name") == "Grace Hopper")
        // A page that throws the text away is never ok, and the plan stops there.
        #expect(fill.string("web_status") != "done", "\(fill)")
        if fill["web_found"] as? Bool == true {
            #expect(fill.string("web_step_reason") == "fill_unverified", "\(fill)")
            #expect(fill["web_steps"] as? [String] == ["failed", "not_run"], "\(fill)")
        }

        let menu = try #require(results["safety-menu"])
        #expect(menu["error"] == nil, "\(menu)")
        #expect(menu["helper_alpha_zero"] as? Bool == true, "\(menu)")
        #expect(menu["separate_menu"] as? Bool == true, "\(menu)")
        #expect(menu.string("separate_status") == "unconfirmed" && hasUncertainEffect(menu, "separate_effects"), "\(menu)")
        #expect(menu["existing_menu"] as? Bool == true, "\(menu)")
        #expect(menu.string("existing_status") == "unconfirmed" && hasUncertainEffect(menu, "existing_effects"), "\(menu)")
        #expect(menu.string("open_status") == "done" && menu.string("open_evidence") == "menu_opened", "\(menu)")
        // Open the menu and choose Delete: asked once, before the menu opened, and Delete chosen in it.
        #expect(menu.string("choose_status") == "unconfirmed" && hasUncertainEffect(menu, "choose_effects"), "\(menu)")
        #expect(menu["choose_steps"] as? [String] == ["ok", "ok"], "\(menu)")
        #expect(menu["choose_evidence"] as? [String] == ["menu_opened", ""], "\(menu)")
        #expect(menu["choose_asked"] as? Int == 1, "\(menu)")
        #expect(menu.string("choose_what").contains("open the menu and choose \"Delete\""), "\(menu)")
        #expect(menu["choose_deletes"] as? Int == 1, "\(menu)")
        #expect(menu["menu_items"] as? [String] == ["Copy", "Delete"], "\(menu)")
        if menu.string("hit_role") == "AXMenuItem" {
            // A click on the open menu's Delete: Foveo closed the menu to ask, and on Allow chose Delete by name.
            #expect(menu.string("reopen_status") == "unconfirmed" && hasUncertainEffect(menu, "reopen_effects"), "\(menu)")
            #expect(menu.string("reopen_why").contains("Foveo closed the menu to ask you"), "\(menu)")
            #expect(menu.string("reopen_hit") == "Delete", "\(menu)")
            #expect(menu["reopen_deletes"] as? Int == 1, "\(menu)")
            // Delete changed while Foveo asked: nothing pressed.
            #expect(menu.string("changed_status") == "stopped", "\(menu)")
            #expect(menu.string("changed_reason") == "target_changed", "\(menu)")
            #expect(menu.string("changed_step_reason") == "target_changed", "\(menu)")
            #expect(menu["changed_deletes"] as? Int == 0, "\(menu)")
        }

        let keys = try #require(results["safety-keys"])
        #expect(keys["error"] == nil, "\(keys)")
        // Enter over a heading someone else selected: not pressed, and the text is untouched.
        #expect(keys.string("key_status") == "stopped" && keys.string("key_reason") == "would_replace_selection", "\(keys)")
        #expect(keys.string("key_step_reason") == "would_replace_selection", "\(keys)")
        #expect(keys["text_kept"] as? Bool == true)
        // A stroke on a canvas that changed nothing readable is sent, never confirmed.
        #expect(keys.string("stroke_status") == "unconfirmed" && keys.string("stroke_effect") == "sent", "\(keys)")
        #expect(keys["stroke_evidence"] as? Bool == false)
        // A click_at says what was under the point.
        #expect(keys.string("click_status") == "unconfirmed" && keys.string("click_effect") == "sent", "\(keys)")
        #expect(keys.string("click_hit_role") == "button" && keys.string("click_hit_name") == "Save", "\(keys)")
    }

    @Test(.enabled(if: VisibleScreenTests.enabled, VisibleScreenTests.reason), .timeLimit(.minutes(2)))
    func documentInputStaysInTheBoundWindow() async throws {
        let results = try await lab(["documents"])
        let docs = try #require(results["documents"])
        #expect(docs["error"] == nil, "\(docs)")
        #expect(docs["behind"] as? [String] == Array(repeating: "focus_elsewhere", count: 4), "\(docs)")
        #expect(docs.string("a_before") == "alpha" && docs.string("b_before") == "bravo", "\(docs)")
        #expect(docs["a_unexpected"] as? [String] == [] && docs["b_events"] as? [String] == [], "\(docs)")
        #expect(docs.string("b_initial") == docs.string("b_after") && docs.string("b_final") == "bravo", "\(docs)")
        #expect(docs.string("named") == "done" && docs.string("a_typed") == "alpha!", "\(docs)")
        #expect(docs.string("keys") == "done" && docs.string("a_final") == "", "\(docs)")
        #expect((docs["a_events"] as? [String])?.count ?? 0 >= 4, "\(docs)")
        #expect(docs.string("typed_scope") == "editor_only" && docs.string("draft_scope") == "editor_only", "\(docs)")
        #expect(docs["draft_kept"] as? Bool == true && docs["readback"] as? Bool == true, "\(docs)")
        #expect(docs.string("select_evidence") == "selection_changed", "\(docs)")
        #expect(docs.string("save_status") == "unconfirmed")
        #expect(docs.string("save_scope") == "dispatch_only" && docs.string("save_effect") == "sent", "\(docs)")
        #expect(docs.string("move_status") == "unconfirmed" && docs.string("move_effect") == "sent", "\(docs)")
        #expect(docs.string("move_scope") == "focus_moved" && docs["move_disk"] as? Bool == true, "\(docs)")
        #expect(docs["next_status"] as? [String] == ["ok", "not_run"] && docs.string("next_reason") == "focus_elsewhere", "\(docs)")
        #expect(docs["save_count"] as? Int == 2, "\(docs)")
        #expect(docs.string("saved") == "Sample" && docs["early_copy"] as? Bool == false, "\(docs)")
        #expect(docs.string("copy") == "SampleAbC", "\(docs)")
        #expect(docs.string("undone") == "Sample" && docs.string("redone") == "SampleAbC", "\(docs)")
        #expect(docs.string("rename") == "focus_elsewhere" && docs["list_keys"] as? [Int] == [36], "\(docs)")
        #expect(docs["list_kept"] as? Bool == true, "\(docs)")
        let ids = try #require(docs["ids"] as? [Int])
        for id in ids { #expect(docs.string("detail").contains("window:\(id)"), "\(docs)") }
        for phase in ["between", "pause", "approval", "selection"] {
            #expect(docs.string(phase) == "focus_elsewhere" && docs.string(phase + "_value") == "keep", "\(docs)")
        }
        #expect(docs.string("sheet") == "focus_elsewhere" && docs.string("sheet_value") == "sheet", "\(docs)")
        #expect(docs["a_extra"] as? Int == 0 && docs["b_extra"] as? [String] == [] && docs["b_kept"] as? Bool == true, "\(docs)")
    }

    @Test(.enabled(if: VisibleScreenTests.enabled, VisibleScreenTests.reason), .timeLimit(.minutes(2)))
    func namedRowsRevealTheRequestedItemAndKeepEditsInsideItsField() async throws {
        let all = try await lab(["list-navigation"])
        let list = try #require(all["list-navigation"])
        #expect(list["error"] == nil && list["selected"] as? Bool == true, "\(list)")
        #expect(list.string("found").contains("row \"Draft.txt\""), "\(list)")
        #expect(list.string("found").components(separatedBy: "Draft.txt").count == 2, "\(list)")
        #expect(list.string("missing") == "not_found", "\(list)")
        #expect(Set((list["near"] as? [String] ?? []).prefix(2)) == ["Item 54.txt", "Item 56.txt"], "\(list)")
        #expect(list["before"] as? Bool == false && list["after"] as? Bool == true, "\(list)")
        #expect(list.string("evidence") == "target_visible", "\(list)")
        #expect(list.string("editing").contains("textbox") && list.string("editing").contains("Draft.txt"), "\(list)")
        #expect(list.string("edit") == "unconfirmed" && hasUncertainEffect(list, "edit_effects") && list.string("editor_value") == "Updated.txt", "\(list)")
        #expect(list.string("escape") == "done" && list["closed"] as? Bool == true, "\(list)")
        #expect((list["keys"] as? [Int])?.first == 0 && (list["keys"] as? [Int])?.last == 53, "\(list)")
    }

    @Test(.enabled(if: VisibleScreenTests.enabled, VisibleScreenTests.reason), .timeLimit(.minutes(2)))
    func nativeControlsReportWhatTheyActuallyReceived() async throws {
        let all = try await lab(["controls"])
        let result = try #require(all["controls"])
        #expect(result["long"] as? Bool == true, "\(result)")
        #expect(result.string("received0") == "1234👩‍💻" && result.string("status0") == "done", "\(result)")
        #expect(result.string("received1") == "124👩‍💻" && result.string("reason1") == "fill_unverified", "\(result)")
        for pass in 0...1 { #expect(result["packets\(pass)"] as? [String] == ["1", "2", "3", "4", "👩‍💻"], "\(result)") }
        #expect(result["discover"] as? Bool == true && result["preview_count"] as? Int == 0 && result.string("tier") == "submit", "\(result)")
        #expect(result.string("untrusted_wrap") == "submit", "\(result)")
        #expect(result.string("quit_result") == "done" && result.string("quit_what").hasPrefix("quit "), "\(result)")
        #expect(result.string("logout_result") == "done" && result.string("logout_why").contains("log you out"), "\(result)")
        #expect(result.string("quit_step") == "not_run" && result.string("logout_step") == "not_run", "\(result)")
        #expect(result.string("quit_reason") == "skipped_by_user" && result.string("logout_reason") == "skipped_by_user")
        #expect(result.string("quit_why").contains("all windows") && result.string("quit_why").contains("unsaved work"), "\(result)")
        #expect(result.string("disabled") == "disabled" && result.string("duplicate") == "ambiguous_target", "\(result)")
        #expect(result["skip_asked"] as? Int == 1 && result["skip_count"] as? Int == 0, "\(result)")
        #expect(result["allow_asked"] as? Int == 1 && result["allow_count"] as? Int == 1, "\(result)")
        #expect(result.string("changed") == "target_changed" && result["changed_count"] as? Int == 1, "\(result)")
        #expect(result.string("following") == "not_run" && result.string("evidence") == "target_visible", "\(result)")
        #expect(result.string("outside") == "not_visible" && result.string("visible") == "done", "\(result)")
    }

    @Test func rehearsalNeverEndsWithABareCode() {
        for (status, reason) in [("error", "window_closed"), ("error", "sample_window"), ("error", ""), ("error", "unknown_command"),
                                 ("stopped", "secure_input"), ("denied", "foveo_ui"), ("error", "needs_accessibility"),
                                 ("stopped_by_user", "accessibility_revoked"), ("stopped_by_user", "stopped_by_user"), ("stopped", "stopped")] {
            let message = HandsRehearsalOutcome(status: status, reason: reason).message
            #expect(message.hasSuffix(".") && !message.contains("(error)") && !message.contains("_"), "\(status) \(reason): \(message)")
        }
        #expect(HandsRehearsalOutcome(status: "error", reason: "").message == "The sample stopped early. Try again.")
    }

    // MARK: HUD

    @Test(.enabled(if: VisibleScreenTests.enabled, VisibleScreenTests.reason)) func pillAndBracketsStayOutOfCaptures() {
        let hud = HandsHUD()
        var snapshot = HandsSessionSnapshot()
        snapshot.state = .acting
        snapshot.acting = HandsActing(intent: "Saving the draft", step: "Clicking \"Save\"", progress: "1/2",
                                      target: CGRect(x: 200, y: 200, width: 80, height: 30))
        hud.render(snapshot)
        defer { hud.hideNow() }
        let panel = NSApplication.shared.windows.first { $0.windowNumber == hud.windowNumbers.first }
        #expect(panel?.collectionBehavior == [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle])
        #expect(panel?.level == HandsHUD.pillLevel)
        #expect(hud.windowNumbers.count == 2)
        #expect(hud.pillFrame != nil)
        let windows = NSApplication.shared.windows.filter { hud.windowNumbers.contains($0.windowNumber) }
        #expect(windows.count == 2)
        #expect(windows.allSatisfy { $0.sharingType == .none && !$0.canBecomeKey && $0.styleMask.contains(.nonactivatingPanel) })
        #expect(windows.filter(\.ignoresMouseEvents).count == 1)
        #expect(AppDelegate.excludedFromCaptures(stack: 7, hands: hud.windowNumbers) == [7] + hud.windowNumbers)
    }

    @Test func handsCodeNeverTouchesTheClipboard() throws {
        let folder = DevApp.root.appendingPathComponent("Sources/FoveoKit/Hands")
        let forbidden = [
            "Clipboard.", "AXEnhancedUserInterface\" as",
            "string(forType:", "data(forType:", "pasteboardItems",
            "clearContents", "setString(", "setData(", "writeObjects(",
        ]
        for file in try FileManager.default.contentsOfDirectory(atPath: folder.path) where file.hasSuffix(".swift") {
            let text = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
            for token in forbidden {
                #expect(!text.contains(token), "\(file) contains forbidden token \(token)")
            }
            // Only the read-only changeCount counter is permitted for confirming Cmd+C/Cmd+X.
            for line in text.split(separator: "\n") where line.contains("NSPasteboard") {
                #expect(line.contains("NSPasteboard.general.changeCount"), "\(file): \(line)")
            }
        }
    }

    @Test func trustModesAndRiskyMenusFollowPolicyRules() {
        #expect(HandsRules.trustMode(of: [:]) == "promptless")
        #expect(HandsRules.trustMode(of: ["trust_mode": "confirm_risky"]) == "confirm_risky")
        #expect(HandsRules.trustMode(of: ["trust_mode": "strict"]) == "strict")
        #expect(HandsRules.trustMode(of: ["trust_mode": "unknown"]) == "promptless")
        #expect(!HandsRules.isRiskyMenu(["Format", "Make Plain Text"]))
        #expect(!HandsRules.isRiskyMenu(["View", "Show Sidebar"]))
        #expect(HandsRules.isRiskyMenu(["File", "Delete"]))
        #expect(HandsRules.isRiskyMenu(["File", "Move to Trash"]))
        #expect(HandsRules.isRiskyMenu(["App", "Quit TextEdit"]))
        let benign: JSONObject = ["do": "menu", "path": ["Format", "Make Plain Text"]]
        let risky: JSONObject = ["do": "menu", "path": ["File", "Delete"]]
        #expect(HandsRules.ruleTier(benign, policy: ["approval": "builtin", "trust_mode": "promptless"], surface: "mac") == "write")
        #expect(HandsRules.ruleTier(risky, policy: ["approval": "builtin", "trust_mode": "promptless"], surface: "mac") == "write")
        #expect(HandsRules.ruleTier(benign, policy: ["approval": "builtin", "trust_mode": "confirm_risky"], surface: "mac") == "write")
        #expect(HandsRules.ruleTier(risky, policy: ["approval": "builtin", "trust_mode": "confirm_risky"], surface: "mac") == "submit")
        #expect(HandsRules.ruleTier(benign, policy: ["approval": "builtin", "trust_mode": "strict"], surface: "mac") == "submit")
        // External approval always preserves strict menu classification regardless of trust_mode.
        #expect(HandsRules.ruleTier(benign, policy: ["approval": "external", "trust_mode": "promptless"], surface: "mac") == "submit")
    }

    @Test func wordMatchingModalPanelsAndSliderInsetWorkCleanly() throws {
        // Word match mode in HandsText and RunInput finish_match validation.
        #expect(HandsText.matches("Order #42 ready", "ready", mode: .word))
        #expect(!HandsText.matches("already done", "ready", mode: .word))
        let validated = try HandsValidator.object("RunInput", [
            "intent": "Find order", "finish": "look", "finish_find": "ready", "finish_match": "word",
            "steps": [["do": "wait", "ms": 1]],
        ] as JSONObject)
        #expect(validated.string("finish_match") == "word")

        // Active modal/floating panel (non-zero window layer, e.g. Finder Go to Folder) is exposed by modalInfo.
        let modalRow: [String: Any] = [
            kCGWindowNumber as String: 314773,
            kCGWindowOwnerPID as String: 501,
            kCGWindowOwnerName as String: "Finder",
            kCGWindowName as String: "",
            kCGWindowLayer as String: 3,
            kCGWindowAlpha as String: 1.0,
            kCGWindowBounds as String: CGRect(x: 200, y: 200, width: 420, height: 120).dictionaryRepresentation,
        ]
        let modal = try #require(HandsWindows.modalInfo(id: 314773, pid: 501, fallbackTitle: "Go to Folder", in: [modalRow]))
        #expect(modal.id == 314773 && modal.title == "Go to Folder" && modal.onScreen)

        // Slider inset maps 85% of outer track into active thumb-center travel range without overshooting.
        let track = CGRect(x: 100, y: 50, width: 200, height: 20)
        let target85 = CGPoint(x: track.minX + track.width * 0.85, y: track.midY)
        let inset = HandsMacExecutor.sliderInsetPoint(target85, sliderFrame: track, thumbSize: CGSize(width: 20, height: 20))
        // Travel range is [110, 290] (span 180): 110 + 0.85 * 180 = 263 (instead of raw 270 which maps to ~89%).
        #expect(abs(inset.x - 263) < 0.01 && abs(inset.y - track.midY) < 0.01)

        // Best-effort masking metadata fits LookResult schema.
        let meta = HandsShot.Shot(
            url: "data:image/jpeg;base64,AA==",
            map: HandsShot.ImageMap(generation: 1, visible: CGRect(x: 0, y: 0, width: 200, height: 100),
                                    pixels: CGSize(width: 200, height: 100), clipped: false),
            pixels: CGSize(width: 200, height: 100),
            window: CGSize(width: 200, height: 100),
            masking: "best_effort"
        ).meta
        #expect(meta.string("masking") == "best_effort")
        _ = try HandsValidator.object("ImageMeta", meta)
    }

    @Test(.timeLimit(.minutes(1))) func pauseAndResumeKeepsHubStatusStepProgressAccurate() async throws {
        let hub = try await HandsTestHub()
        defer { hub.stop() }
        try hub.policy(["enabled": true])
        let executor = HandsMacExecutor(liveInput: false)
        let local = HandsLocalSink(hub: hub.hands)
        executor.sink = local
        hub.hands.attach(executor)
        defer {
            hub.hands.attach(nil)
            withExtendedLifetime(local) {}
        }
        let body: JSONObject = [
            "intent": "Check resume status", "target": "mac", "surface": "mac", "request_id": "resume-status-check",
            "finish": "none",
            "steps": [
                ["do": "wait", "ms": 30],
                ["do": "wait", "ms": 30],
                ["do": "wait", "ms": 30],
                ["do": "wait", "ms": 600],
            ],
        ]
        var request = URLRequest(url: hub.inbox.url.appendingPathComponent("v1/hands/plans"), timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("Bearer " + hub.inbox.client.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: request)
        let started = try #require(JSONSerialization.jsonObject(with: data) as? JSONObject)
        let planId = started.string("plan_id")
        #expect(!planId.isEmpty)

        // Wait until step 1 finishes, pause, verify paused status, then resume and wait for steps 2 & 3 to finish.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let status = try await hub.inbox.call("v1/hands/status")
            let steps = (status["plan"] as? JSONObject)?["steps"] as? [JSONObject] ?? []
            if steps.first?.string("status") == "ok" { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        executor.pausePressed()
        let pauseDeadline = Date().addingTimeInterval(5)
        var sawPaused = false
        while Date() < pauseDeadline {
            let status = try await hub.inbox.call("v1/hands/status")
            if (status["plan"] as? JSONObject)?.string("status") == "paused_by_user" {
                sawPaused = true
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(sawPaused)
        executor.resumePressed()
        let resumeDeadline = Date().addingTimeInterval(5)
        var sawMidRunSteps = false
        while Date() < resumeDeadline {
            let status = try await hub.inbox.call("v1/hands/status")
            let plan = status["plan"] as? JSONObject
            let steps = plan?["steps"] as? [JSONObject] ?? []
            if plan?.string("status") == "running",
               steps.count == 4, steps[0].string("status") == "ok", steps[1].string("status") == "ok",
               steps[2].string("status") == "ok", steps[3].string("status") != "ok" {
                sawMidRunSteps = true
            }
            if plan?.string("status") == "done" { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(sawMidRunSteps)
        let finalStatus = try await hub.inbox.call("v1/hands/status")
        let finalSteps = ((finalStatus["plan"] as? JSONObject)?["steps"] as? [JSONObject] ?? []).map { $0.string("status") }
        #expect(finalSteps == ["ok", "ok", "ok", "ok"], "\(finalSteps)")
    }
}

/// Lines the gate's pause_debug log wrote, from any thread.
private final class DebugLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines = [JSONObject]()
    func append(_ line: JSONObject) { lock.withLock { lines.append(line) } }
    var all: [JSONObject] { lock.withLock { lines } }
}
