import AppKit

/// Real-Accessibility scenarios on the sample form, for the `foveo-hands-lab` test host. They need a
/// launched, running app (macOS only serves a process's Accessibility tree after it finishes launching),
/// which the shared unit-test process must not become, so the tests run them in that small host and check
/// what it reports. Nothing in Foveo for Mac calls this. It lives in FoveoKit because the executor is
/// internal; the host sees only this one entry point.
package enum HandsLabHarness {
    package static let scenarios = ["eight", "look", "guards", "takeover", "stop", "mcp", "open"]
    package static let rehearsalScenarios = ["rehearsal", "rehearsal-untrusted"]

    @MainActor
    package static func run(_ scenario: String) async -> [String: Any] {
        do {
            var out = try await body(scenario)
            out["scenario"] = scenario
            return out
        } catch {
            return ["scenario": scenario, "error": String(describing: error)]
        }
    }

    struct Timeout: Error {}

    final class Sink: HandsExecutorSink, @unchecked Sendable {
        private let lock = NSLock()
        private var results = [JSONObject]()
        private var events = [JSONObject]()
        var onEvent: ((JSONObject) -> Void)?

        func result(_ body: JSONObject) { lock.withLock { results.append(body) } }

        @discardableResult func event(_ body: JSONObject) -> Bool {
            lock.withLock { events.append(body) }
            onEvent?(body)
            return true
        }

        var kinds: [String] { lock.withLock { events.map { $0.string("kind") } } }

        func next(timeout: TimeInterval = 20) async throws -> JSONObject {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if let first = lock.withLock({ results.isEmpty ? nil : results.removeFirst() }) {
                    return first["result"] as? JSONObject ?? ["error": first.string("error")]
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            throw Timeout()
        }
    }

    @MainActor
    private static func lab() async throws -> HandsLab {
        let lab = HandsLab()
        lab.show()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if HandsWindows.list().contains(where: { $0.id == lab.windowID }),
               HandsWindows.element(for: lab.windowID, pid: getpid()) != nil { return lab }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw Timeout()
    }

    @MainActor
    private static func command(_ lab: HandsLab, _ steps: [JSONObject]) -> JSONObject {
        ["id": "c1", "kind": "run", "plan_id": "p_lab", "approval": "builtin", "ask": [Int](),
         "plan": ["target": "window:\(lab.windowID)", "intent": "Fill in the sample", "pace": "fast", "finish": "none",
                  "steps": steps] as JSONObject]
    }

    private static func statuses(_ result: JSONObject) -> [String] {
        (result["steps"] as? [JSONObject] ?? []).map { $0.string("status") }
    }

    private static func target(_ role: String, _ name: String) -> JSONObject { ["role": role, "name": name] }

    /// The Settings "Try it on a sample" button, pressed for real: the real rehearsal on the real executor,
    /// started the way Settings starts it, with no waiting for the window first.
    @MainActor
    private static func rehearsal(trusted: Bool) async throws -> [String: Any] {
        let executor = HandsMacExecutor(liveInput: false)
        executor.personPace = { "fast" }
        let rehearsal = HandsRehearsal(executor: executor, trusted: { trusted })
        rehearsal.pause = 50
        var finished: [HandsRehearsalOutcome] = []
        rehearsal.finished = { finished.append($0) }
        rehearsal.start()
        let sample = rehearsal.lab
        let deadline = Date().addingTimeInterval(30)
        while finished.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        return ["status": finished.first?.status ?? "timeout", "reason": finished.first?.reason ?? "",
                "message": finished.first?.message ?? "", "opened_window": sample != nil,
                "name": sample?.name.stringValue ?? "", "email": sample?.email.stringValue ?? "",
                "plan": sample?.plan.titleOfSelectedItem ?? "", "subscribed": sample?.subscribe.state == .on,
                "saves": sample?.saves ?? -1]
    }

    @MainActor
    private static func body(_ scenario: String) async throws -> [String: Any] {
        if scenario == "rehearsal" { return try await rehearsal(trusted: true) }
        if scenario == "rehearsal-untrusted" { return try await rehearsal(trusted: false) }
        let lab = try await lab()
        defer { lab.close() }
        let executor = HandsMacExecutor(liveInput: false)
        executor.personPace = { "fast" }
        let sink = Sink()
        executor.sink = sink
        defer { withExtendedLifetime(sink) {} }

        switch scenario {
        case "eight":
            let clipboard = NSPasteboard.general.changeCount
            executor.receive(command(lab, [
                ["do": "fill", "target": target("textbox", "Name"), "text": "Ada Lovelace"],
                ["do": "fill", "target": target("textbox", "Email"), "text": "ada@example.com"],
                ["do": "select", "target": target("combobox", "Plan"), "option": "Pro"],
                ["do": "toggle", "target": target("checkbox", "Subscribe to updates"), "on": true],
                ["do": "press", "target": target("button", "Save")],
                ["do": "wait", "until": ["text": "Saved for Ada"], "ms": 3000],
                ["do": "assert", "expect": ["visible": target("button", "Save")]],
                ["do": "focus", "target": target("textbox", "Email")],
            ]))
            let result = try await sink.next()
            return ["status": result.string("status"), "steps": statuses(result), "name": lab.name.stringValue,
                    "email": lab.email.stringValue, "plan": lab.plan.titleOfSelectedItem ?? "", "subscribed": lab.subscribe.state == .on,
                    "saves": lab.saves, "clipboard_unchanged": NSPasteboard.general.changeCount == clipboard,
                    "finished_events": sink.kinds.filter { $0 == "step.finished" }.count]

        case "look":
            executor.receive(["id": "l1", "kind": "look", "input": ["target": "window:\(lab.windowID)"] as JSONObject])
            let look = try await sink.next()
            let outline = look.string("outline")
            let line = outline.split(separator: "\n").first { $0.contains("button \"Save\"") } ?? ""
            let ref = line.range(of: "[").flatMap { open in line.range(of: "]").map { String(line[open.upperBound..<$0.lowerBound]) } } ?? ""
            executor.receive(command(lab, [["do": "press", "target": ["ref": ref]]]))
            let pressed = try await sink.next()
            let savesAfterPress = lab.saves
            lab.save.removeFromSuperview()
            executor.receive(command(lab, [["do": "press", "target": ["ref": ref]]]))
            let stale = try await sink.next()
            return ["outline": outline, "ref": ref, "window": (look["binding"] as? JSONObject)?["window"] as? Int ?? 0,
                    "lab_window": Int(lab.windowID), "pressed": pressed.string("status"), "saves_after_press": savesAfterPress,
                    "stale_status": stale.string("status"), "stale_reason": stale.string("reason"), "saves_after_stale": lab.saves]

        case "guards":
            executor.receive(command(lab, [["do": "fill", "target": target("textbox", "Password"), "text": "hunter2"]]))
            let secure = try await sink.next()
            executor.receive(command(lab, [["do": "press", "target": target("textbox", "a")]]))
            let ambiguous = try await sink.next()
            HandsGuard.allowOwn(lab.windowID, false)
            let listed = executor.targets().contains { $0.string("id") == "window:\(lab.windowID)" }
            executor.receive(command(lab, [["do": "press", "target": target("button", "Save")]]))
            let own = try await sink.next()
            return ["secure_reason": secure.string("reason"), "password_empty": lab.password.stringValue.isEmpty,
                    "ambiguous_reason": ambiguous.string("reason"), "ambiguous_context": ambiguous.string("context"),
                    "own_listed": listed, "own_status": own.string("status"), "own_reason": own.string("reason"), "saves": lab.saves]

        case "takeover":
            // The person takes over as soon as the first step finishes.
            sink.onEvent = { event in
                if event.string("kind") == "step.finished", event["step"] as? Int == 1 { executor.gate.pauseByYou(.pointer) }
            }
            executor.receive(command(lab, [
                ["do": "fill", "target": target("textbox", "Name"), "text": "Grace"],
                ["do": "press", "target": target("button", "Save")],
            ]))
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let paused = executor.gate.current == .pausedByYou
            let savesWhilePaused = lab.saves
            let tookOver = sink.kinds.contains("human.took_over")
            executor.resumePressed()
            let result = try await sink.next()
            return ["paused": paused, "saves_while_paused": savesWhilePaused, "took_over_event": tookOver,
                    "status": result.string("status"), "saves": lab.saves, "resumed_event": sink.kinds.contains("plan.resumed")]

        case "stop":
            sink.onEvent = { event in
                if event.string("kind") == "step.started", event["step"] as? Int == 2 { executor.stopPressed() }
            }
            executor.receive(command(lab, [
                ["do": "fill", "target": target("textbox", "Name"), "text": "Grace"],
                ["do": "press", "target": target("button", "Save")],
                ["do": "press", "target": target("button", "Save")],
            ]))
            let result = try await sink.next()
            return ["status": result.string("status"), "steps": statuses(result), "saves": lab.saves]

        case "mcp":
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("foveo-hands-lab-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            let hub = LocalHub(directory: folder.appendingPathComponent(".foveo"))
            let url = try await hub.start()
            defer { hub.stop() }
            let hands = HandsHub(directory: hub.store.directory, store: hub.store)
            hub.install(hands)
            _ = try hands.policy.write(["enabled": true], store: hub.store)
            let local = HandsLocalSink(hub: hands)
            executor.sink = local
            defer { withExtendedLifetime(local) {} }
            hands.attach(executor)
            let token = try hub.store.prepare()
            var request = URLRequest(url: url.appendingPathComponent("mcp"), timeoutInterval: 30)
            request.httpMethod = "POST"
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "hands_run", "arguments": [
                    "intent": "Fill in the sample", "target": "window:\(lab.windowID)", "request_id": "r1", "pace": "fast",
                    "finish": "none", "steps": [
                        ["do": "fill", "target": target("textbox", "Name"), "text": "Ada"],
                        ["do": "press", "target": target("button", "Save")],
                    ],
                ] as JSONObject] as JSONObject,
            ] as JSONObject)
            let (data, _) = try await URLSession(configuration: .ephemeral).data(for: request)
            let reply = (try JSONSerialization.jsonObject(with: data) as? JSONObject)?["result"] as? JSONObject ?? [:]
            let text = ((reply["content"] as? [JSONObject])?.first)?.string("text") ?? "{}"
            let result = (try JSONSerialization.jsonObject(with: Data(text.utf8)) as? JSONObject) ?? [:]
            let log = hands.policy.recent(limit: 50)
            let logText = String(decoding: (try? Data(contentsOf: hands.policy.directory.appendingPathComponent("hands/log.jsonl"))) ?? Data(), as: UTF8.self)
            hands.attach(nil)
            return ["status": result.string("status"), "saves": lab.saves, "name": lab.name.stringValue,
                    "logged_finish": log.contains { $0.string("kind") == "plan.finished" }, "log_has_text": logText.contains("\"Ada\"")]

        case "open":
            // A plan on "mac" starts with no window: a step that needs one stops before acting.
            func onMac(_ id: String, _ steps: [JSONObject]) -> JSONObject {
                ["id": id, "kind": "run", "plan_id": "p_\(id)", "approval": "builtin", "ask": [Int](),
                 "plan": ["target": "mac", "intent": "Open the sample", "pace": "fast", "finish": "none", "steps": steps] as JSONObject]
            }
            executor.receive(onMac("none", [["do": "press", "target": target("button", "Save")]]))
            let none = try await sink.next()
            // Its open binds the window that came forward, and the rest of the plan acts there through real
            // Accessibility. The stand-in opener "opens" this sample (nothing real ever launches here).
            let opened = HandsAtomic(0)
            executor.opener = HandsOpener(
                find: { $0 == "Sample" ? HandsApps.Found(url: Bundle.main.bundleURL, bundle: "local.foveo.sample", name: "Sample") : nil },
                app: { _ in opened.value += 1; return .success([getpid()]) },
                url: { _ in .failure(.init(code: "live_input_off")) })
            executor.receive(onMac("open", [
                ["do": "open", "app": "Sample"],
                ["do": "fill", "target": target("textbox", "Name"), "text": "Ada"],
                ["do": "press", "target": target("button", "Save")],
            ]))
            let result = try await sink.next()
            let first = (result["steps"] as? [JSONObject])?.first ?? [:]
            return ["none_status": none.string("status"), "none_reason": none.string("reason"), "status": result.string("status"),
                    "steps": statuses(result), "target": first.string("target"), "lab_window": Int(lab.windowID),
                    "opened": Int(opened.value), "name": lab.name.stringValue, "saves": lab.saves]

        default:
            return ["error": "unknown scenario"]
        }
    }
}
