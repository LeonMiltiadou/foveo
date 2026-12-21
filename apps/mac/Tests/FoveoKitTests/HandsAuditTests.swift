import AppKit
import Testing
@testable import FoveoKit

/// The Hands safety and reliability audit on Calculator, TextEdit, Finder and Freeform: default guardrails,
/// honest refs and window lists, tiles SwiftUI calls disabled, text changes that count, Finder with no window,
/// and a stop that never waits behind a running plan. Everything here is silent: no window, no pointer. The
/// paths that need a real window (context menus, dialogs, static text, focus) run in the lab host
/// (`HandsTests.macHandsAuditOnARealWindow`, on CI or with FOVEO_VISIBLE_TESTS=1).
@MainActor
struct HandsAuditTests {
    init() { Outside.makeInert() }

    private func onMac(_ id: String, _ steps: [JSONObject], trustMode: String? = nil) -> JSONObject {
        var command: JSONObject = ["id": id, "kind": "run", "plan_id": "p_\(id)", "approval": "builtin", "ask": [Int](),
                                   "plan": ["target": "mac", "intent": "Open an app", "finish": "none", "steps": steps] as JSONObject]
        if let trustMode { command["trust_mode"] = trustMode }
        return command
    }

    // MARK: Default guardrails

    @Test func passwordManagersAreHardStopsAndMessagingAsksFirst() {
        for bundle in ["com.apple.keychainaccess", "com.apple.Passwords", "com.1password.1password", "com.agilebits.onepassword7",
                       "com.bitwarden.desktop", "com.lastpass.LastPass", "com.dashlane.dashlanephonefinal", "org.keepassxc.keepassxc",
                       "in.sinew.Enpass-Desktop"] {
            #expect(HandsGuard.stop(app: bundle) == .passwordManager, "\(bundle)")
            #expect(HandsGuard.stop(bundle: bundle, own: false, window: 1, title: "Vault", chromeHands: false) == .passwordManager, "\(bundle)")
            #expect(!HandsGuard.askFirst(bundle: bundle), "\(bundle) is a hard stop, never only ask-first")
        }
        for bundle in ["com.apple.MobileSMS", "net.whatsapp.WhatsApp", "desktop.WhatsApp", "com.apple.mail", "com.tinyspeck.slackmacgap",
                       "org.whispersystems.signal-desktop", "ru.keepcoder.Telegram", "com.hnc.Discord", "com.microsoft.Outlook",
                       "com.readdle.smartemail-Mac", "com.superhuman.Electron"] {
            #expect(HandsGuard.askFirst(bundle: bundle), "\(bundle)")
            #expect(HandsGuard.stop(app: bundle) == nil, "\(bundle)")
            #expect(HandsGuard.askFirstWhy(app: "Messages", bundle: bundle).contains("send messages or mail"))
        }
        // Terminals and System Settings stay ask-first, with the private panes hard stops.
        for bundle in ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "com.github.wez.wezterm",
                       "org.alacritty", "com.apple.systempreferences", "com.apple.Settings"] {
            #expect(HandsGuard.askFirst(bundle: bundle), "\(bundle)")
            #expect(HandsGuard.stop(app: bundle) == nil, "\(bundle)")
        }
        #expect(HandsGuard.stop(bundle: "com.apple.Settings", own: false, window: 1, title: "Passwords", chromeHands: false) == .systemSecurity)
        #expect(HandsGuard.stop(bundle: "com.apple.Settings", own: false, window: 1, title: "Wi-Fi", chromeHands: false) == nil)
        #expect(!HandsGuard.askFirst(bundle: "com.apple.calculator"))
        #expect(HandsGuard.text[.passwordManager]?.contains("password manager") == true)
    }

    @Test(.timeLimit(.minutes(1))) func aPlanNeverOpensAPasswordManagerAndAsksBeforeMessages() async throws {
        let executor = HandsMacExecutor(liveInput: false)
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        let opens = HandsAtomic(0)
        let apps: [String: HandsApps.Found] = [
            "1Password": .init(url: URL(fileURLWithPath: "/Applications/1Password.app"), bundle: "com.1password.1password", name: "1Password"),
            "Keychain Access": .init(url: URL(fileURLWithPath: "/System/Applications/Utilities/Keychain Access.app"), bundle: "com.apple.keychainaccess", name: "Keychain Access"),
            "Messages": .init(url: URL(fileURLWithPath: "/System/Applications/Messages.app"), bundle: "com.apple.MobileSMS", name: "Messages"),
        ]
        executor.opener = HandsOpener(find: { apps[$0] }, app: { _ in opens.value += 1; return .failure(.init(code: "live_input_off")) },
                                      url: { _ in .failure(.init(code: "live_input_off")) })
        for name in ["1Password", "Keychain Access"] {
            executor.receive(onMac(UUID().uuidString, [["do": "open", "app": name]]))
            let result = try await sink.next()
            #expect(result.string("status") == "denied" && result.string("reason") == "password_manager", "\(result)")
        }
        #expect(opens.value == 0)

        // In promptless default, password managers stay hard stops while Messages skips the routine prompt.
        executor.receive(onMac("messages-promptless", [["do": "open", "app": "Messages"]], trustMode: "promptless"))
        let promptless = try await sink.next()
        #expect(promptless.string("reason") == "live_input_off", "\(promptless)")
        #expect(opens.value == 1)

        // In confirm_risky mode, Messages asks in the pill first, and says why; declined, nothing opens.
        var asking = JSONObject()
        sink.onEvent = { event in
            if event.string("kind") == "step.asking" { asking = event; executor.answerPressed("deny") }
        }
        executor.receive(onMac("messages", [["do": "open", "app": "Messages"]], trustMode: "confirm_risky"))
        let declined = try await sink.next()
        #expect(declined.string("reason") == "app_declined", "\(declined)")
        #expect(asking.string("why").contains("send messages or mail"), "\(asking)")
        #expect(opens.value == 1)

        // A built-in app question obeys the same limit as an individual step.
        sink.onEvent = nil
        var pending = onMac("messages-pending", [["do": "open", "app": "Messages"]], trustMode: "confirm_risky")
        pending["decision_timeout_ms"] = 1000
        executor.receive(pending)
        let denied = try await sink.next(timeout: 4)
        #expect(denied.string("status") == "denied" && denied.string("reason") == "timeout", "\(denied)")
        #expect(opens.value == 1)
    }

    @Test(.timeLimit(.minutes(1))) func statusReportsTheBuiltInGuardsApartFromThePersonsLists() async throws {
        let hub = try await HandsTestHub()
        defer { hub.stop() }
        try hub.policy(["enabled": true])
        let status = try await hub.inbox.call("v1/hands/status")
        let policy = try #require(status["policy"] as? JSONObject)
        #expect(policy["ask_apps"] as? Int == 0 && policy["deny_apps"] as? Int == 0)
        let guards = try #require(policy["builtin_guards"] as? JSONObject)
        let hard = try #require(guards["hard_stop_apps"] as? JSONObject)
        let ask = try #require(guards["ask_first_apps"] as? JSONObject)
        #expect(hard["password_managers"] as? Int == HandsGuard.passwordManagers.count)
        #expect(hard["system_security"] as? Int == HandsGuard.systemSecurity.count)
        #expect(ask["terminals"] as? Int == HandsGuard.terminals.count)
        #expect(ask["system_settings"] as? Int == 2)
        #expect(ask["messaging_and_mail"] as? Int == HandsGuard.messaging.count)
        #expect(guards.string("note").contains("always on"))
        // The MCP tool says so too.
        let tools = HandsHub.toolDescriptors.first { $0.string("name") == "hands_status" }
        #expect(tools?.string("description").contains("builtin_guards") == true)
        #expect(tools?.string("description").contains("only the Space you are on") == true)
    }

    // MARK: Refs, window lists and outlines

    private func node(_ pid: Int32, _ axRole: String, _ name: String, enabled: Bool = true) -> HandsNode {
        HandsNode(element: AXUIElementCreateApplication(pid), axRole: axRole, subrole: "", role: HandsAX.role(axRole, ""), name: name,
                  value: nil, enabled: enabled, focused: false, frame: CGRect(x: 0, y: 0, width: 10, height: 10), identifier: "",
                  children: [], titleElement: nil)
    }

    private func failure(_ result: Result<HandsNode, HandsRefs.Failure>) -> HandsRefs.Failure? {
        if case .failure(let failure) = result { return failure }
        return nil
    }

    @Test func aRefNoLookGaveIsUnknownNotStale() {
        let refs = HandsRefs()
        // Before any look at all, every ref is unknown.
        #expect(failure(refs.resolve("g1:e1", read: { _ in nil })) == .unknownRef)
        refs.nextGeneration()
        let save = node(94_001, "AXButton", "Save")
        let ref = refs.register(save)
        #expect(ref == "g1:e1")
        #expect(failure(refs.resolve("g1:e999", read: { _ in nil })) == .unknownRef)
        #expect(failure(refs.resolve("g9:e1", read: { _ in nil })) == .unknownRef)
        #expect(failure(refs.resolve("nonsense", read: { _ in nil })) == .unknownRef)
        // A ref a look gave whose control has gone is stale, not unknown.
        #expect(failure(refs.resolve(ref, read: { _ in nil })) == .staleRef)
        #expect((try? refs.resolve(ref, read: { _ in save }).get()) != nil)
        // An old look that was let go: the same control, unchanged, still resolves, under its ref now.
        for _ in 0..<5 { refs.nextGeneration() }
        var now: String?
        #expect((try? refs.resolve(ref, read: { _ in save }, rebound: { now = $0 }).get()) != nil)
        #expect(now == "g6:e1")
        // Changed since (renamed), or gone: stale.
        #expect(failure(refs.resolve(ref, read: { _ in self.node(94_001, "AXButton", "Clear") })) == .staleRef)
        #expect(failure(refs.resolve(ref, read: { _ in nil })) == .staleRef)
        #expect(HandsRefs.Failure.unknownRef.rawValue == "unknown_ref")
    }

    @Test func aRefMixingTwoLooksIsUnknown() {
        let refs = HandsRefs()
        refs.nextGeneration()
        let save = node(94_002, "AXButton", "Save")
        #expect(refs.register(save) == "g1:e1")
        refs.nextGeneration()
        let open = node(94_003, "AXButton", "Open")
        #expect(refs.register(open) == "g2:e2")
        // Each look gave one number: the other pairing was never given out.
        #expect(failure(refs.resolve("g1:e2", read: { _ in open })) == .unknownRef)
        #expect(failure(refs.resolve("g2:e1", read: { _ in save })) == .unknownRef)
        #expect((try? refs.resolve("g2:e2", read: { _ in open }).get()) != nil)
    }

    @Test func aMenuBelongsToTheWindowItOpenedOver() {
        let a = CGWindowID(11), b = CGWindowID(12)
        // B in front on the right, A behind on the left.
        let windows: [(id: CGWindowID, bounds: CGRect)] = [(b, CGRect(x: 500, y: 0, width: 500, height: 600)),
                                                          (a, CGRect(x: 0, y: 0, width: 600, height: 600))]
        let overA = CGRect(x: 50, y: 50, width: 150, height: 100)
        let overB = CGRect(x: 700, y: 50, width: 150, height: 100)
        #expect(HandsMacExecutor.menuBelongs(overA, to: [a], windows: windows))
        #expect(!HandsMacExecutor.menuBelongs(overB, to: [a], windows: windows))
        #expect(HandsMacExecutor.menuBelongs(overB, to: [b], windows: windows))
        // Spanning both: its owner cannot be told, so it is no one's.
        let spanning = CGRect(x: 450, y: 50, width: 150, height: 100)
        #expect(!HandsMacExecutor.menuBelongs(spanning, to: [a], windows: windows))
        // Hanging off the window's edge onto the desktop still belongs to it; over nothing at all, it does not.
        #expect(HandsMacExecutor.menuBelongs(CGRect(x: -60, y: 550, width: 150, height: 100), to: [a], windows: windows))
        #expect(!HandsMacExecutor.menuBelongs(CGRect(x: 2000, y: 50, width: 150, height: 100), to: [a], windows: windows))
        #expect(!HandsMacExecutor.menuBelongs(.zero, to: [a], windows: windows))
    }

    private func row(_ id: Int, pid: Int, app: String, title: String, bounds: CGRect = CGRect(x: 0, y: 0, width: 600, height: 400)) -> [String: Any] {
        [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid, kCGWindowOwnerName as String: app,
         kCGWindowName as String: title, kCGWindowLayer as String: 0, kCGWindowAlpha as String: 1.0,
         kCGWindowBounds as String: bounds.dictionaryRepresentation]
    }

    @Test func panelHelpersAndHiddenAppsAreNeverOfferedAsWindows() {
        let onScreen = [row(1, pid: 10, app: "TextEdit", title: "Untitled"), row(2, pid: 10, app: "TextEdit", title: "Save Panel Accessory View")]
        let all = onScreen + [
            row(3, pid: 10, app: "TextEdit", title: "Open Panel Accessory View"),
            row(4, pid: 11, app: "Freeform", title: "Board"),
            row(5, pid: 12, app: "Notes", title: "Hidden note"),
        ]
        // Notes is hidden: its windows are not on another Space, so they are not offered.
        let list = HandsWindows.merge(onScreen: onScreen, all: all) { $0 != 12 }
        #expect(list.map(\.id) == [1, 4], "\(list.map(\.title))")
        #expect(HandsWindows.isHelper(title: "Save Panel Accessory View"))
        #expect(!HandsWindows.isHelper(title: "Accessory notes"))
    }

    @Test func galleryTilesSwiftUICallsDisabledStillPressButButtonsDoNot() {
        #expect(HandsAX.role("AXLayoutItem", "") == "cell")
        #expect(!node(1, "AXLayoutItem", "Board", enabled: false).refuses)
        #expect(!node(1, "AXCell", "Board", enabled: false).refuses)
        #expect(!node(1, "AXGroup", "Board", enabled: false).refuses)
        #expect(node(1, "AXButton", "Delete", enabled: false).refuses)
        #expect(node(1, "AXMenuItem", "Delete", enabled: false).refuses)
        #expect(!node(1, "AXButton", "Delete").refuses)
    }

    @Test func longValuesAreCutAtTwoHundredAndSaySo() throws {
        let long = String(repeating: "word ", count: 80)
        let compact = HandsAX.cut(long, HandsMacExecutor.valueLimit(full: false))
        #expect(compact.cut && compact.text.count == 200 && compact.text.hasSuffix("…"))
        let full = HandsAX.cut(long, HandsMacExecutor.valueLimit(full: true))
        #expect(!full.cut && full.text == long.trimmingCharacters(in: .whitespaces))
        #expect(HandsAX.cut("2,000", 200).text == "2,000" && !HandsAX.cut("2,000", 200).cut)
        _ = try HandsValidator.object("LookResult", ["generation": 1, "binding": ["surface": "mac"], "outline": "x", "truncated": true] as JSONObject)
        _ = try HandsValidator.object("PreviewResult", ["generation": 1, "binding": ["surface": "mac"],
                                                        "steps": [["i": 1, "resolved": "late", "tier": "unknown", "missing": true]]] as JSONObject)
    }

    @Test func aKeyThatChangesOnlyShownTextIsConfirmed() {
        var before = HandsObserved()
        before.texts = "0"
        var after = before
        after.texts = "2,000"
        #expect(HandsObserved.effect(before: before, after: after) == "confirmed")
        // A text read cut short is never taken for a change.
        after.texts = nil
        #expect(HandsObserved.effect(before: before, after: after) == "sent")
    }

    @Test func deleteMoveToTrashAndDiscardAreSubmitWords() {
        for label in ["Delete", "Move to Trash", "Erase", "Discard Changes", "Send"] {
            #expect(HandsRules.ruleTier(["do": "press", "target": ["role": "menuitem", "name": label]], policy: [:]) == "submit", "\(label)")
        }
        #expect(HandsRules.ruleTier(["do": "press", "target": ["role": "button", "name": "7"]], policy: [:]) == "write")
    }

    // MARK: Finder with no window

    @Test(.timeLimit(.minutes(1))) func anAppWithNoWindowIsAskedForOne() async throws {
        let executor = HandsMacExecutor(liveInput: false)
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        let reopened = HandsAtomic(0)
        let finder = HandsApps.Found(url: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"), bundle: "com.apple.finder", name: "Finder")
        executor.opener = HandsOpener(find: { $0 == "Finder" ? finder : nil },
                                      app: { _ in .success([pid_t(999_991)]) },
                                      url: { _ in .failure(.init(code: "live_input_off")) },
                                      reopen: { app in
                                          if app.bundle == "com.apple.finder" { reopened.value += 1 }
                                          return .failure(.init(code: "live_input_off"))
                                      },
                                      running: { _ in true })
        executor.receive(onMac("finder", [["do": "open", "app": "Finder"]]))
        let result = try await sink.next()
        #expect(reopened.value == 1, "\(result)")
        #expect(result.string("status") == "unconfirmed")
        #expect(result.string("reason") == "effect_unconfirmed")
    }

    @Test(.timeLimit(.minutes(1))) func aColdLaunchIsNeverAskedToReopen() async throws {
        let executor = HandsMacExecutor(liveInput: false)
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        let reopened = HandsAtomic(0)
        let finder = HandsApps.Found(url: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"), bundle: "com.apple.finder", name: "Finder")
        executor.opener = HandsOpener(find: { $0 == "Finder" ? finder : nil },
                                      app: { _ in .success([pid_t(999_992)]) },
                                      url: { _ in .failure(.init(code: "live_input_off")) },
                                      reopen: { _ in reopened.value += 1; return .failure(.init(code: "live_input_off")) },
                                      running: { _ in false })
        executor.receive(onMac("finder-cold", [["do": "open", "app": "Finder"]]))
        _ = try await sink.next()
        #expect(reopened.value == 0)
    }

    // MARK: Stop never waits behind a running plan

    /// Its own connections, so long polls of other tests running alongside never hold its requests in a queue.
    private static let session = URLSession(configuration: .ephemeral)

    private func post(_ inbox: TestInbox, _ path: String, _ body: JSONObject, timeout: TimeInterval = 15) async throws -> JSONObject {
        var request = URLRequest(url: inbox.url.appendingPathComponent(path), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer " + inbox.client.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await Self.session.data(for: request)
        return try #require(JSONSerialization.jsonObject(with: data) as? JSONObject)
    }

    private func tool(_ inbox: TestInbox, _ name: String, _ arguments: JSONObject) async throws -> String {
        let reply = try await post(inbox, "mcp", ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                                  "params": ["name": name, "arguments": arguments] as JSONObject])
        let result = reply["result"] as? JSONObject
        return ((result?["content"] as? [JSONObject])?.first)?.string("text") ?? ""
    }

    @Test(.timeLimit(.minutes(1))) func stopEndsARunningPlanWithinHalfASecond() async throws {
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
        // An eight-second plan, held open by hands_run over MCP while it runs.
        let inbox = hub.inbox
        let running = Task {
            try await tool(inbox, "hands_run", ["intent": "Wait a while", "target": "mac", "surface": "mac", "request_id": "long-wait",
                                                "finish": "none", "steps": [["do": "wait", "ms": 8000]]])
        }
        let deadline = Date().addingTimeInterval(10)
        var status = ""
        while Date() < deadline {
            status = (hub.hands.snapshot().active)?.string("status") ?? ""
            if status == "running", executor.isBusy { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(status == "running")
        let start = Date()
        let stopped = try await tool(inbox, "hands_stop", ["action": "stop"])
        let answered = Date().timeIntervalSince(start)
        // hands_run, held open by the running plan, answers at once too.
        let reply = try await running.value
        let replied = Date().timeIntervalSince(start)
        // And the plan has really ended, the executor free, well inside its eight seconds.
        while Date().timeIntervalSince(start) < 5, hub.hands.snapshot().active != nil || executor.isBusy {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let ended = Date().timeIntervalSince(start)
        #expect(answered < 0.5, "hands_stop took \(answered)s")
        #expect(replied < 0.5, "hands_run took \(replied)s to answer after hands_stop")
        #expect(hub.hands.snapshot().active == nil && !executor.isBusy)
        #expect(ended < 0.5, "the running plan took \(ended)s to end after hands_stop")
        #expect(reply.contains("\"stopp"), "\(reply)")
        #expect(stopped.contains("\"ok\":true"), "\(stopped)")
    }
}
