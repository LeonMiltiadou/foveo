import Foundation
import Network
import Testing
@testable import FoveoKit

/// Agents on this Mac reaching Hands: the loopback hub while Eyes is remote, live MCP handshakes,
/// `notifications/tools/list_changed`, and what Settings → Hands makes of it all. Nothing here opens a
/// window, touches the real `~/.foveo`, an agent's config or the saved Hub address.
// One at a time: each test runs a hub, and several spawn the relay, which is enough load on a small CI runner.
@Suite(.serialized)
@MainActor
struct HandsAgentConnectTests {
    init() { Outside.makeInert() }

    // MARK: Loopback Hands while Eyes is on a Remote Machine Hub

    @Test func loopbackFollowsHandsOnlyWhileEyesIsRemote() {
        typealias S = HandsService
        #expect(S.loopbackAction(eyesIsRemote: true, enabled: true, running: false) == .start)
        #expect(S.loopbackAction(eyesIsRemote: true, enabled: true, running: true) == .none)
        #expect(S.loopbackAction(eyesIsRemote: true, enabled: false, running: true) == .stop)
        #expect(S.loopbackAction(eyesIsRemote: true, enabled: false, running: false) == .none)
        // This Mac is the Eyes inbox: Eyes owns the hub, Hands never starts or stops it.
        #expect(S.loopbackAction(eyesIsRemote: false, enabled: true, running: false) == .none)
        #expect(S.loopbackAction(eyesIsRemote: false, enabled: false, running: true) == .none)
    }

    // The main actor is shared with CI's on-screen Accessibility tests, which hold it for a while.
    @Test(.timeLimit(.minutes(2))) func remoteEyesHubStartsLoopbackHandsAndStopsItWhenHandsTurnsOff() async throws {
        let folder = try TempFolder()
        let directory = folder.url.appendingPathComponent(".foveo")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let service = HandsService(directory: directory, liveInput: false)
        // Only the hub is under test: no Accessibility executor walking real windows on CI's main thread.
        service.accessibilityCheck = { false }
        let inbox = LocalInbox(directory: directory, port: 0, isolated: true)
        inbox.hands = { service }
        service.inbox = inbox
        let remote = "https://devbox.example.ts.net"
        service.eyesAddress = { remote }
        let savedAddress = BridgeSettings.address
        defer { inbox.stop() }

        // Hands off: nothing listens.
        service.refresh()
        #expect(service.loopbackStart == nil && !inbox.isRunning)

        try service.setEnabled(true)
        await service.loopbackStart?.value
        let url = try #require(inbox.url)
        #expect(inbox.isRunning && service.hub != nil)
        #expect(url.host == "127.0.0.1")

        // A local agent reaches the Hands tools over the loopback hub.
        let token = try inbox.hub!.store.prepare()
        let (initialized, session) = try await MCPWire.post(url, token: token, MCPWire.initialize("claude-code"))
        let capabilities = try #require((initialized["result"] as? JSONObject)?["capabilities"] as? JSONObject)
        #expect((capabilities["tools"] as? JSONObject)?["listChanged"] as? Bool == true)
        let (listed, _) = try await MCPWire.post(url, token: token, MCPWire.request(2, "tools/list"), session: session)
        #expect(MCPWire.toolNames(listed).contains("hands_status"))
        #expect(MCPWire.toolNames(listed).contains("get_pins"))

        // Eyes stays on the remote Hub, untouched.
        #expect(service.eyesAddress() == remote)
        #expect(BridgeSettings.address == savedAddress)

        // Hands off: the loopback hub goes away cleanly.
        try service.setEnabled(false)
        #expect(!inbox.isRunning && service.hub == nil && inbox.url == nil)
        await #expect(throws: (any Error).self) {
            _ = try await MCPWire.post(url, token: token, MCPWire.request(3, "tools/list"), session: session)
        }
        #expect(BridgeSettings.address == savedAddress)
    }

    // MARK: Live MCP handshakes

    @Test(.timeLimit(.minutes(1))) nonisolated func handshakeTracksClientAndWhetherItsToolListHoldsHands() async throws {
        let hub = try await HandsTestHub()
        defer { hub.stop() }
        let url = hub.inbox.url, token = hub.inbox.client.token
        let (_, session) = try await MCPWire.post(url, token: token, MCPWire.initialize("claude-code", version: "2.1.0"))
        let id = try #require(session)

        var clients = hub.inbox.hub.mcpClients()
        #expect(clients.count == 1)
        #expect(clients.first?.name == "claude-code" && clients.first?.agent == "Claude Code")
        #expect(clients.first?.version == "2.1.0" && clients.first?.handsVisible == nil)

        // Listed while Hands is off.
        _ = try await MCPWire.post(url, token: token, MCPWire.request(2, "tools/list"), session: id)
        #expect(hub.inbox.hub.mcpClients().first?.handsVisible == false)

        // Hands turns on: the client still holds its old list, so Settings says to reload.
        try hub.policy(["enabled": true])
        clients = hub.inbox.hub.mcpClients()
        #expect(clients.first?.handsVisible == false)
        var rows = HandsAgentRow.rows(detected: [], configured: ["Claude Code"], sessions: clients, handsOn: true)
        #expect(rows.map(\.state) == [.needsReload])

        // It lists again: it can now see Hands.
        let (listed, _) = try await MCPWire.post(url, token: token, MCPWire.request(3, "tools/list"), session: id)
        #expect(MCPWire.toolNames(listed).contains("hands_run"))
        clients = hub.inbox.hub.mcpClients()
        #expect(clients.first?.handsVisible == true)
        rows = HandsAgentRow.rows(detected: [], configured: ["Claude Code"], sessions: clients, handsOn: true)
        #expect(rows.map(\.state) == [.liveWithHands])

        // Closing the session forgets it.
        try await MCPWire.delete(url, token: token, session: id)
        #expect(hub.inbox.hub.mcpClients().isEmpty)
    }

    // MARK: notifications/tools/list_changed

    @Test(.timeLimit(.minutes(1))) nonisolated func httpStreamHearsToolsListChangedWhenHandsFlips() async throws {
        let hub = try await HandsTestHub()
        defer { hub.stop() }
        let url = hub.inbox.url, token = hub.inbox.client.token
        // No session, no stream: the optional stream is declined the way every client expects.
        let declined = try await MCPWire.openStream(url, token: token, session: "unknown")
        declined.bytes.task.cancel()
        #expect(declined.status == 405)

        let (_, session) = try await MCPWire.post(url, token: token, MCPWire.initialize("Cursor"))
        let stream = try await MCPWire.openStream(url, token: token, session: try #require(session))
        defer { stream.bytes.task.cancel() }
        #expect(stream.status == 200)
        var lines = stream.bytes.lines.makeAsyncIterator()
        #expect(try await lines.next()?.hasPrefix(": connected") == true)

        try hub.policy(["enabled": true])
        hub.hands.checkTools()
        #expect(try await MCPWire.nextData(&lines) == ["jsonrpc": "2.0", "method": "notifications/tools/list_changed"] as NSDictionary)

        try hub.policy(["enabled": false])
        hub.hands.checkTools()
        #expect(try await MCPWire.nextData(&lines)?["method"] as? String == "notifications/tools/list_changed")
    }

    @Test(.timeLimit(.minutes(1))) nonisolated func stdioRelayPushesToolsListChangedWhenHandsFlips() async throws {
        let hub = try await HandsTestHub()
        defer { hub.stop() }
        let process = Process()
        process.executableURL = DevApp.root.appendingPathComponent(".build/debug/foveo-mcp")
        process.environment = ["FOVEO_HOME": hub.inbox.hub.store.directory.path,
                               "FOVEO_PORT": String(try #require(hub.inbox.url.port))]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let reader = LineReader(output.fileHandleForReading, process: process)
        func send(_ message: JSONObject) throws {
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: message) + Data([10]))
        }

        try send(MCPWire.initialize("claude-ai"))
        #expect(try await reader.next()["id"] as? Int == 1)
        try send(MCPWire.request(2, "tools/list"))
        #expect(!MCPWire.toolNames(try await reader.next()).contains("hands_status"))
        #expect(hub.inbox.hub.mcpClients().first?.agent == "Claude Desktop")
        #expect(hub.inbox.hub.mcpClients().first?.handsVisible == false)

        // Hands on: the relay notices hands.json and tells the client, unprompted.
        try hub.policy(["enabled": true])
        #expect(try await reader.next()["method"] as? String == "notifications/tools/list_changed")
        try send(MCPWire.request(3, "tools/list"))
        #expect(MCPWire.toolNames(try await reader.next()).contains("hands_status"))
        #expect(hub.inbox.hub.mcpClients().first?.handsVisible == true)

        // Hands off again: one more notice.
        try hub.policy(["enabled": false])
        #expect(try await reader.next()["method"] as? String == "notifications/tools/list_changed")

        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @Test nonisolated func relayWatchFiresOnEveryContentChangeAndNothingElse() throws {
        let folder = try TempFolder()
        let file = folder.url.appendingPathComponent("hands.json")
        final class Count: @unchecked Sendable { var value = 0 }
        let count = Count()
        let watch = HandsToolsWatch(policy: file) { count.value += 1 }
        #expect(!watch.check())
        try Data(#"{"enabled":true}"#.utf8).write(to: file)
        #expect(watch.check())
        // Touched, same contents: nothing to say.
        try Data(#"{"enabled":true}"#.utf8).write(to: file)
        #expect(!watch.check())
        // A field the hub would reject still counts: the hub, not the relay, decides what shows.
        try Data(#"{"enabled":true,"unknown":1}"#.utf8).write(to: file)
        #expect(watch.check())
        try FileManager.default.removeItem(at: file)
        #expect(watch.check())
        #expect(count.value == 3)

        // The relay forwarded a list built while Hands was on, then off and on again before a tick: the client
        // holds the "off" list, so the restored policy still counts as a change.
        try Data(#"{"enabled":true}"#.utf8).write(to: file)
        watch.check()
        watch.listed(from: Data(#"{"enabled":false}"#.utf8))
        #expect(watch.check())
        #expect(!watch.check())
    }

    @Test(.timeLimit(.minutes(1))) nonisolated func stdioRelayReintroducesItsClientAndOutlastsTheHub() async throws {
        let inbox = try await TestInbox()
        defer { inbox.hub.stop() }
        // The relay reaches the hub through a proxy the test can take down without freeing a port.
        let proxy = try await LoopbackProxy(target: try #require(inbox.url.port))
        defer { proxy.stop() }
        let process = Process()
        process.executableURL = DevApp.root.appendingPathComponent(".build/debug/foveo-mcp")
        process.environment = ["FOVEO_HOME": inbox.hub.store.directory.path, "FOVEO_PORT": String(proxy.port)]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let reader = LineReader(output.fileHandleForReading, process: process)
        func send(_ message: JSONObject) throws {
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: message) + Data([10]))
        }
        try send(MCPWire.initialize("claude-ai"))
        #expect(try await reader.next()["id"] as? Int == 1)

        // The hub forgets the client between two requests, as a restarted hub would. The relay introduces
        // its client again, and the list it serves is recorded against the new session.
        let forgotten = try #require(inbox.hub.mcpClients().first?.id)
        try await MCPWire.delete(inbox.url, token: inbox.client.token, session: forgotten)
        #expect(inbox.hub.mcpClients().isEmpty)
        try send(MCPWire.request(2, "tools/list"))
        #expect(!MCPWire.toolNames(try await reader.next()).isEmpty)
        var clients = inbox.hub.mcpClients()
        #expect(clients.map(\.agent) == ["Claude Desktop"] && clients.first?.id != forgotten)
        #expect(clients.first?.handsVisible == false)

        // Unreachable during a request: the client gets an answer, not a dead server, and the relay stays.
        proxy.down = true
        try send(MCPWire.request(3, "tools/list"))
        let reply = try await reader.next()
        #expect(reply["id"] as? Int == 3)
        #expect((reply["error"] as? JSONObject)?["code"] as? Int == -32000)
        #expect(process.isRunning)

        // Back again: the next request re-introduces the client first, then goes through.
        let before = try #require(clients.first?.id)
        proxy.down = false
        try send(MCPWire.request(4, "tools/list"))
        #expect(!MCPWire.toolNames(try await reader.next()).isEmpty)
        clients = inbox.hub.mcpClients()
        #expect(clients.map(\.agent) == ["Claude Desktop"] && clients.first?.id != before)
        #expect(clients.first?.handsVisible == false)

        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @Test(.timeLimit(.minutes(1))) nonisolated func aListServedBetweenTicksMovesTheBaseline() async throws {
        let hub = try await HandsTestHub()
        defer { hub.stop() }
        final class Count: @unchecked Sendable {
            let lock = NSLock()
            var value = 0
            func bump() { lock.withLock { value += 1 } }
            var current: Int { lock.withLock { value } }
        }
        let count = Count()
        hub.hands.observeTools { count.bump() }
        // A client saw Hands mid-flip: everyone else hears about it, and the flip back is not missed.
        hub.hands.servedTools(handsVisible: true)
        hub.hands.servedTools(handsVisible: true)
        hub.hands.checkTools()
        let deadline = Date().addingTimeInterval(5)
        while count.current < 2, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(count.current == 2)
    }

    @Test(.timeLimit(.minutes(1))) nonisolated func aRevokedDeviceStopsHearingAndHandsCallsCountAsActivity() async throws {
        let hub = try await HandsTestHub()
        defer { hub.stop() }
        let url = hub.inbox.url, token = hub.inbox.client.token
        try hub.policy(["enabled": true])
        hub.hands.checkTools()

        // Two sessions on the master token; the older one calls a Hands tool and becomes the latest.
        let (_, first) = try await MCPWire.post(url, token: token, MCPWire.initialize("claude-code"))
        try await Task.sleep(for: .milliseconds(20))
        let (_, second) = try await MCPWire.post(url, token: token, MCPWire.initialize("claude-code"))
        try await Task.sleep(for: .milliseconds(20))
        _ = try await MCPWire.post(url, token: token, MCPWire.request(5, "tools/call", ["name": "hands_status", "arguments": JSONObject()]),
                                   session: first)
        let sessions = hub.inbox.hub.mcpClients()
        #expect(sessions.first?.id == first && sessions.last?.id == second)

        // A paired device opens a stream, then is revoked: the next change closes it instead of reaching it.
        let code = try await hub.inbox.call("pair/code", JSONObject()).string("code")
        let device = try await hub.inbox.call("pair/redeem", ["code": code], auth: nil).string("token")
        let (_, session) = try await MCPWire.post(url, token: device, MCPWire.initialize("Cursor"))
        let stream = try await MCPWire.openStream(url, token: device, session: try #require(session))
        defer { stream.bytes.task.cancel() }
        #expect(stream.status == 200)
        var lines = stream.bytes.lines.makeAsyncIterator()
        #expect(try await lines.next()?.hasPrefix(": connected") == true)
        let devices = try await hub.inbox.call("devices")["devices"] as? [JSONObject] ?? []
        let id = try #require(devices.first?.string("id"))
        var revoke = URLRequest(url: url.appendingPathComponent("devices/\(id)"), timeoutInterval: 5)
        revoke.httpMethod = "DELETE"
        revoke.setValue(token, forHTTPHeaderField: "X-Foveo-Token")
        _ = try await MCPWire.session.data(for: revoke)
        try hub.policy(["enabled": false])
        hub.hands.checkTools()
        #expect(try await MCPWire.nextData(&lines) == nil)
    }

    // MARK: Settings → Hands

    @Test func settingsMapsEveryAgentToOneHonestState() {
        let now = Date()
        func session(_ name: String, _ hands: Bool?, ago: TimeInterval) -> MCPClientSession {
            MCPClientSession(id: UUID().uuidString, name: name, lastSeen: now.addingTimeInterval(-ago), handsVisible: hands)
        }
        let sessions = [
            session("claude-code", true, ago: 5),
            // A long-closed Claude Code window that listed before Hands was on never pins it amber.
            session("claude-code", false, ago: 3_600),
            session("cursor", false, ago: 30),
            session("mcp-inspector", true, ago: 10),
        ]
        let detected = ["Claude Code", "Cursor", "VS Code", "Claude Desktop"]
        let configured: Set<String> = ["Claude Code", "Cursor", "Claude Desktop"]

        let on = HandsAgentRow.rows(detected: detected, configured: configured, sessions: sessions, handsOn: true)
        #expect(on.map(\.name) == ["Claude Code", "Cursor", "VS Code", "Claude Desktop", "mcp-inspector"])
        #expect(on.map(\.state) == [.liveWithHands, .needsReload, .notConnected, .configured, .liveWithHands])
        #expect(on.map(\.live) == [true, true, false, false, true])
        #expect(on.map(\.connectable) == [true, true, true, true, false])

        // Hands off: connected agents are simply connected, never "ready" or "reload".
        let off = HandsAgentRow.rows(detected: detected, configured: configured, sessions: sessions, handsOn: false)
        #expect(off.map(\.state) == [.configured, .configured, .notConnected, .configured, .configured])

        var snapshot = HandsSettingsSnapshot(enabled: true, accessibility: true, agents: on)
        #expect(snapshot.canCopyTestPrompt)
        snapshot.accessibility = false
        #expect(!snapshot.canCopyTestPrompt)
        snapshot = HandsSettingsSnapshot(enabled: true, accessibility: true,
                                         agents: [HandsAgentRow(name: "Codex", state: .notConnected)])
        #expect(!snapshot.canCopyTestPrompt)
        #expect(HandsSettingsModel.testPrompt == "Use Foveo Hands to list my open windows.")
    }

    @Test func connectAndCopyPromptStayInTheTab() {
        let model = HandsSettingsModel(snapshot: HandsSettingsSnapshot(
            enabled: true, accessibility: true, agents: [HandsAgentRow(name: "Claude Code", state: .notConnected)]))
        #expect(!model.snapshot.canCopyTestPrompt)
        model.connect("Claude Code")
        #expect(model.snapshot.agents.map(\.state) == [.configured])
        #expect(model.snapshot.canCopyTestPrompt)
        model.copyTestPrompt()
        #expect(model.promptCopied)
    }
}

/// Raw MCP over the hub's Streamable HTTP endpoint, with the session header the test needs to see. It has a
/// session of its own, so its long-lived event streams never take connections the rest of the suite shares.
enum MCPWire {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 32
        return URLSession(configuration: config)
    }()

    static func request(_ id: Int, _ method: String, _ params: JSONObject = [:]) -> JSONObject {
        ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
    }

    static func initialize(_ client: String, version: String = "1.0") -> JSONObject {
        request(1, "initialize", ["protocolVersion": "2025-06-18", "capabilities": JSONObject(),
                                  "clientInfo": ["name": client, "version": version]])
    }

    static func toolNames(_ reply: JSONObject) -> [String] {
        ((reply["result"] as? JSONObject)?["tools"] as? [JSONObject] ?? []).map { $0.string("name") }
    }

    private static func base(_ url: URL, token: String, session: String?) -> URLRequest {
        var request = URLRequest(url: url.appendingPathComponent("mcp"), timeoutInterval: 5)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        return request
    }

    static func post(_ url: URL, token: String, _ message: JSONObject, session: String? = nil) async throws -> (JSONObject, String?) {
        var request = base(url, token: token, session: session)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: message)
        let (data, response) = try await MCPWire.session.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        try #require(http.statusCode == 200)
        let reply = try #require(JSONSerialization.jsonObject(with: data) as? JSONObject)
        return (reply, http.value(forHTTPHeaderField: "Mcp-Session-Id"))
    }

    static func delete(_ url: URL, token: String, session: String) async throws {
        var request = base(url, token: token, session: session)
        request.httpMethod = "DELETE"
        let (_, response) = try await MCPWire.session.data(for: request)
        try #require((response as? HTTPURLResponse)?.statusCode == 204)
    }

    static func openStream(_ url: URL, token: String, session: String) async throws -> (status: Int, bytes: URLSession.AsyncBytes) {
        var request = base(url, token: token, session: session)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30
        let (bytes, response) = try await MCPWire.session.bytes(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, bytes)
    }

    /// The next `data:` payload on an event stream, skipping comments and event names.
    static func nextData(_ lines: inout AsyncLineSequence<URLSession.AsyncBytes>.AsyncIterator) async throws -> NSDictionary? {
        while let line = try await lines.next() {
            guard line.hasPrefix("data:") else { continue }
            return try JSONSerialization.jsonObject(with: Data(line.dropFirst(5).trimmingCharacters(in: .whitespaces).utf8)) as? NSDictionary
        }
        return nil
    }
}

/// Newline-delimited JSON from a pipe, one message at a time. The blocking read runs on a GCD thread, off
/// the main actor and the cooperative pool. Past its deadline it ends the child, which releases the read,
/// so a missing message fails the test instead of hanging the suite.
final class LineReader: @unchecked Sendable {
    private let handle: FileHandle
    private let process: Process?
    private var buffer = Data()
    init(_ handle: FileHandle, process: Process? = nil) {
        self.handle = handle
        self.process = process
    }

    /// Whatever the pipe holds next, read on a GCD thread rather than the main actor or the cooperative pool.
    static func chunk(_ handle: FileHandle) async -> Data {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async { done.resume(returning: handle.availableData) }
        }
    }

    /// One deadline for the whole line, however many chunks it takes. Cancelling the test ends the child too.
    func next(within seconds: Double = 20) async throws -> JSONObject {
        let process = process
        let deadline = DispatchWorkItem { if process?.isRunning == true { process?.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: deadline)
        defer { deadline.cancel() }
        return try await withTaskCancellationHandler {
            while true {
                if let end = buffer.firstIndex(of: 10) {
                    let line = buffer[buffer.startIndex..<end]
                    buffer = Data(buffer[(end + 1)...])
                    return try #require(JSONSerialization.jsonObject(with: line) as? JSONObject)
                }
                let chunk = await Self.chunk(handle)
                try #require(!chunk.isEmpty, "no message within \(seconds) s")
                buffer.append(chunk)
            }
        } onCancel: {
            if process?.isRunning == true { process?.terminate() }
        }
    }
}

/// A loopback TCP proxy in front of a test hub. While `down`, it drops every new connection, so clients see
/// the hub as unreachable while the port they use stays bound. It rewrites the Host header, which the hub
/// checks against its own port (the hub answers one request per connection, so only the first chunk has it).
final class LoopbackProxy: @unchecked Sendable {
    private let listener: NWListener
    private let target: NWEndpoint.Port
    private let queue = DispatchQueue(label: "foveo.tests.proxy")
    private let lock = NSLock()
    private var isDown = false
    private(set) var port: UInt16 = 0

    var down: Bool {
        get { lock.withLock { isDown } }
        set { lock.withLock { isDown = newValue } }
    }

    init(target: Int) async throws {
        self.target = NWEndpoint.Port(rawValue: UInt16(target))!
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        let listener = listener, queue = queue
        port = try await withCheckedThrowingContinuation { (done: CheckedContinuation<UInt16, Error>) in
            var resumed = false
            listener.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready: resumed = true; done.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error): resumed = true; done.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    private func accept(_ client: NWConnection) {
        client.start(queue: queue)
        guard !down else { return client.cancel() }
        let upstream = NWConnection(host: "127.0.0.1", port: target, using: .tcp)
        upstream.start(queue: queue)
        let host = (Data("Host: 127.0.0.1:\(port)\r\n".utf8), Data("Host: 127.0.0.1:\(target.rawValue)\r\n".utf8))
        pipe(client, to: upstream, rewrite: host)
        pipe(upstream, to: client)
    }

    /// Forwards `from` to `to`, rewriting every `rewrite.0` to `rewrite.1`, also one split across reads: bytes
    /// that could begin the pattern wait for the next read. (A JSON body never ends in one.)
    private func pipe(_ from: NWConnection, to: NWConnection, rewrite: (Data, Data)? = nil, held: Data = Data()) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            var buffer = Data(held)
            buffer.append(data ?? Data())
            var hold = Data()
            if let rewrite {
                while let range = buffer.range(of: rewrite.0) { buffer.replaceSubrange(range, with: rewrite.1) }
                if !(done || error != nil) {
                    let longest = (1..<rewrite.0.count).reversed().first { buffer.count >= $0 && buffer.suffix($0) == rewrite.0.prefix($0) } ?? 0
                    hold = Data(buffer.suffix(longest))
                    buffer = Data(buffer.dropLast(longest))
                }
            }
            if !buffer.isEmpty { to.send(content: buffer, completion: .contentProcessed { _ in }) }
            if done || error != nil {
                to.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in to.cancel() })
                from.cancel()
                return
            }
            self?.pipe(from, to: to, rewrite: rewrite, held: hold)
        }
    }
}
