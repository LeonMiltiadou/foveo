import AppKit
import Testing
@testable import FoveoKit

struct TestInbox {
    let folder: TempFolder
    let hub: LocalHub
    let url: URL
    let client: BridgeClient

    init() async throws {
        folder = try TempFolder()
        hub = LocalHub(directory: folder.url.appendingPathComponent(".foveo"))
        url = try await hub.start()
        client = try BridgeClient(url: url, manualToken: "", config: hub.store.config)
    }

    func call(_ path: String, _ body: JSONObject? = nil, status: Int = 200, auth: String? = "X-Foveo-Token",
              origin: String? = nil, timeout: TimeInterval = 5) async throws -> JSONObject {
        var request = URLRequest(url: url.appendingPathComponent(path), timeoutInterval: timeout)
        if let auth {
            request.setValue((auth == "Authorization" ? "Bearer " : "") + client.token, forHTTPHeaderField: auth)
        }
        if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await BridgeClient.session.data(for: request)
        let actual = (response as? HTTPURLResponse)?.statusCode
        try #require(actual == status)
        if data.isEmpty { return [:] }
        return try #require(JSONSerialization.jsonObject(with: data) as? JSONObject)
    }

    /// Whether `token` is accepted by the hub, and that it is not the master token.
    func acceptsDeviceToken(_ token: String) async throws -> Bool {
        var request = URLRequest(url: url.appendingPathComponent("health"), timeoutInterval: 5)
        request.setValue(token, forHTTPHeaderField: "X-Foveo-Token")
        let (_, response) = try await BridgeClient.session.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode == 200 && token != client.token
    }

    func rpc(_ method: String, _ params: JSONObject = [:]) async throws -> JSONObject {
        // hands_run can hold its HTTP reply for up to 20 seconds.
        let timeout: TimeInterval = method == "tools/call" && params.string("name") == "hands_run" ? 25 : 5
        let reply = try await call("mcp", ["jsonrpc": "2.0", "id": 42, "method": method, "params": params],
                                   auth: "Authorization", timeout: timeout)
        #expect(reply["id"] as? Int == 42)
        return try #require(reply["result"] as? JSONObject)
    }

    func tool(_ name: String, _ arguments: JSONObject = [:]) async throws -> JSONObject {
        try await rpc("tools/call", ["name": name, "arguments": arguments])
    }
}

extension BridgeTests {
    @Test(.timeLimit(.minutes(1))) func compiledProxyTracksRealReceipts() async throws {
        let inbox = try await TestInbox()
        defer { inbox.hub.stop() }
        _ = try await inbox.call("batches", status: 401, auth: nil)
        let shot = Shot(url: try picture(inbox.folder, "batch", note: "Align"))
        _ = try await inbox.client.send(DesktopBatch([.init(shot)], note: "Review"))
        #expect(try await inbox.client.batches().first?.status == .queued)
        let process = Process()
        process.executableURL = DevApp.root.appendingPathComponent(".build/debug/foveo-mcp")
        process.environment = ["FOVEO_HOME": inbox.hub.store.directory.path, "FOVEO_PORT": String(try #require(inbox.url.port))]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        // Read off the main actor: a blocking pipe read there would stall every other main-actor test.
        let reader = LineReader(output.fileHandleForReading, process: process)
        func rpc(_ id: Int, _ method: String, _ params: JSONObject = [:]) async throws -> JSONObject {
            let message: JSONObject = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: message) + Data([10]))
            let reply = try await reader.next()
            #expect(reply["id"] as? Int == id)
            return try #require(reply["result"] as? JSONObject)
        }
        _ = try await rpc(1, "initialize", ["clientInfo": ["name": "Cursor", "version": "1"]])
        #expect(try await inbox.client.connectedClients() == ["Cursor"])
        try input.fileHandleForWriting.write(contentsOf: Data("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n".utf8))
        let list = try await rpc(2, "tools/list")
        #expect((list["tools"] as? [JSONObject])?.count == 4)
        _ = try await inbox.rpc("initialize", ["clientInfo": ["name": "Codex"]])
        _ = try await rpc(3, "tools/call", ["name": "get_pins", "arguments": ["batchId": "#1"]])
        let batch = try #require(try await inbox.client.batches().first)
        #expect(batch.status == .read && batch.readBy == "Cursor" && batch.readAt != nil)
        #expect(batch.pinCount == 1 && !batch.prompt.isEmpty && !batch.createdAt.isEmpty)
        _ = try await rpc(4, "tools/call", ["name": "resolve_pins", "arguments": ["batchId": "#1"]])
        #expect(try await inbox.client.batches().first?.status == .resolved)
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(try await inbox.client.connectedClients() == ["Codex"])
    }

    @Test func unpairedSendCopiesRenderedPNGAndNotesAndQueuesLocally() async throws {
        let home = try TempFolder()
        let shot = Shot(url: try picture(home, "feedback", note: "Is the spacing even?"))
        let session = SendPopover.Session(shots: [shot]) { throw BridgeError.notPaired(local: false) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = LocalInboxStore(directory: home.url.appendingPathComponent(".foveo"))
        try await session.copyAndQueue(in: store, board: board)
        let summary = try #require(store.read().summaries.first)
        #expect(summary.string("status") == "queued")
        let text = try #require(board.string(forType: .string))
        #expect(text.hasPrefix("Foveo batch #1 · "))
        #expect(text.contains("Pin #1") && text.contains("Is the spacing even?"))
        #expect(text.hasSuffix("Use the attached screenshots as context for the notes."))
        let png = try #require(board.data(forType: .png))
        let rendered = try DesktopBatch([.init(shot)], note: "")
        #expect("data:image/png;base64," + png.base64EncodedString() == rendered.captures[0].screenshotDataUrl)
        if case .copied(queued: true) = session.state {} else { Issue.record("Missing copy confirmation") }
    }

    @Test func largeLocalBatchBypassesOnlyTheHTTPEnvelope() async throws {
        let home = try TempFolder()
        let url = home.url.appendingPathComponent("large.png")
        // Noise avoids compressing five frames to a tiny request.
        let context = try #require(CGContext(data: nil, width: 1200, height: 1200, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        guard let pixels = context.data else { throw BridgeError.image }
        arc4random_buf(pixels, context.bytesPerRow * context.height)
        try ImageFile.writePNG(#require(context.makeImage()), to: url, pixelScale: 1)
        let shots = Array(repeating: Shot(url: url, loadPreview: false), count: 5)
        let inputs = shots.map(DesktopBatch.Input.init)
        let batch = try await Task.detached { try DesktopBatch(inputs, note: "") }.value
        #expect(throws: BridgeError.batchLimit) { try batch.encoded() }
        let store = LocalInboxStore(directory: home.url.appendingPathComponent("inbox"))
        let session = SendPopover.Session(shots: shots) { throw BridgeError.notPaired(local: true) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try await session.copyAndQueue(in: store, board: board, rendered: batch)
        #expect(board.pasteboardItems?.count == shots.count)
        #expect(try store.read().captures.count == shots.count)
    }

    @Test func failedLocalStorageStillCopiesEveryImage() async throws {
        let home = try TempFolder()
        let shot = Shot(url: try picture(home, "first", note: "Adjust margin"))
        let blocked = LocalInboxStore(directory: try home.file("not-a-directory"))
        let session = SendPopover.Session(shots: [shot, shot]) { throw BridgeError.notPaired(local: true) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try await session.copyAndQueue(in: blocked, board: board)
        #expect(board.pasteboardItems?.count == 2)
        #expect(board.string(forType: .string)?.hasPrefix("Foveo screenshots · ") == true)
        #expect(board.string(forType: .string)?.contains("Screenshot 2 · Pin #2") == true)
        if case .copied(queued: false) = session.state {} else { Issue.record("Should flag the failed save") }
    }

    // Measures the hub, not the UI: off the main actor, so a busy suite cannot eat its five-second window.
    @Test(.timeLimit(.minutes(1))) nonisolated func idleRelayRefreshesItsOwnHandshake() async throws {
        let inbox = try await TestInbox()
        defer { inbox.hub.stop() }
        let hello = #"{"id":1,"jsonrpc":"2.0","method":"initialize","params":{"clientInfo":{"name":"Cursor"}}}"#
        var session: String?
        _ = try await inbox.client.relay(hello, sessionID: &session)
        let id = try #require(session)
        func lastSeen() async throws -> String {
            let health = try await inbox.call("health")
            let clients = try #require(health["connectedClients"] as? [JSONObject])
            return try #require(clients.first?.string("lastSeenAt"))
        }
        let initial = try await lastSeen()
        let heartbeat = Task { await inbox.client.keepAlive(id, interval: .milliseconds(100)) }
        defer { heartbeat.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            try await Task.sleep(for: .milliseconds(200))
            if try await lastSeen() != initial { return }
        } while ContinuousClock.now < deadline
        Issue.record("An idle relay stopped refreshing its handshake")
    }

    @Test(.timeLimit(.minutes(1))) func failedRelayEndsItsSession() async throws {
        let inbox = try await TestInbox()
        defer { inbox.hub.stop() }
        let process = Process()
        process.executableURL = DevApp.root.appendingPathComponent(".build/debug/foveo-mcp")
        process.environment = ["FOVEO_DIR": inbox.hub.store.directory.path, "FOVEO_PORT": String(try #require(inbox.url.port))]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let hello = #"{"id":1,"jsonrpc":"2.0","method":"initialize","params":{"clientInfo":{"name":"Cursor"}}}"#
        try input.fileHandleForWriting.write(contentsOf: Data((hello + "\n").utf8))
        _ = try await LineReader(output.fileHandleForReading, process: process).next()
        #expect(try await inbox.client.connectedClients() == ["Cursor"])
        try input.fileHandleForWriting.write(contentsOf: Data("invalid\n".utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        #expect(process.terminationStatus != 0)
        #expect(try await inbox.client.connectedClients().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func cliAndSDKReadTheSameInbox() async throws {
        let inbox = try await TestInbox()
        defer { inbox.hub.stop() }
        let shot = Shot(url: try picture(inbox.folder, "sdk", note: "Check the layout"))
        _ = try await inbox.client.send(DesktopBatch([.init(shot)], note: "Review"))
        let port = try #require(inbox.url.port)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", DevApp.root.appendingPathComponent("scripts/test-native-hub.mjs").path, String(port)]
        process.environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin",
                               "FOVEO_DIR": inbox.hub.store.directory.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(try inbox.hub.store.read().next == 3)
    }

    @Test func nativeHubRoundTrip() async throws {
        let inbox = try await TestInbox()
        defer { inbox.hub.stop() }
        let config = inbox.hub.store.config
        let attributes = try FileManager.default.attributesOfItem(atPath: config.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(inbox.client.token.count == 64)
        let same = try inbox.hub.store.prepare() == inbox.client.token
        #expect(same)
        try await inbox.client.verifyLocalBridge()
        #expect(try await inbox.client.connectedTargets().isEmpty)
        _ = try await inbox.call("targets", status: 401, auth: nil)
        _ = try await inbox.call("captures", [:], status: 401, auth: nil)
        _ = try await inbox.call("mcp", [:], status: 401, auth: nil)
        let shot = Shot(url: try picture(inbox.folder, "test", note: "Align the button"))
        let batch = try DesktopBatch([.init(shot)], note: "Review")
        let receipt = try await inbox.client.send(batch)
        #expect(receipt.batchId == "#1")
        #expect(receipt.prompt == "Check Foveo batch #1 (get_pins).")
        let initial = try await inbox.rpc("initialize", ["protocolVersion": "2025-03-26"])
        #expect(initial.string("protocolVersion") == "2025-03-26")
        _ = try await inbox.call("mcp", ["jsonrpc": "2.0", "method": "notifications/initialized"], status: 202)
        let list = try await inbox.rpc("tools/list")
        #expect((list["tools"] as? [JSONObject])?.map { $0.string("name") } == ["get_pins", "resolve_pins", "clear_pins", "pair_device"])
        let result = try await inbox.tool("get_pins", ["batchId": "1"])
        let info = try #require(result["structuredContent"] as? JSONObject)
        let pin = try #require((info["pins"] as? [JSONObject])?.first)
        #expect(pin.string("note") == "Align the button")
        #expect(pin["number"] as? Int == 1)
        let blocks = try #require(result["content"] as? [JSONObject])
        let guidance = try #require(blocks.first?.string("text"))
        #expect(guidance.contains("Align the button"))
        #expect(guidance.contains("only the completed pinIds"))
        let image = try #require(blocks.first { $0.string("type") == "image" })
        #expect(image.string("mimeType") == "image/png")
        let identical = "data:image/png;base64," + image.string("data") == batch.captures[0].screenshotDataUrl
        #expect(identical)
        _ = try await inbox.tool("resolve_pins", ["batchId": "#1", "resolution": "Fixed"])
        let resolved = try await inbox.tool("get_pins", ["status": "resolved"])
        #expect((resolved["content"] as? [JSONObject])?.first?.string("text").contains("Fixed") == true)
        let open = try await inbox.tool("get_pins")
        #expect((open["content"] as? [JSONObject])?.count == 1)
        _ = try await inbox.tool("clear_pins", ["batchId": "1"])
        #expect(try inbox.hub.store.read().captures.isEmpty)
        #expect(try await inbox.client.send(batch).batchId == "#2")
        let browser: JSONObject = ["url": "https://example.org", "pins": [["note": "Spacing", "element": ["selector": "#button"]] as JSONObject],
                                   "screenshotDataUrl": batch.captures[0].screenshotDataUrl]
        _ = try await inbox.call("pins", browser, status: 201, auth: "X-Pin-Token", origin: "chrome-extension://example")
        let directory = try await inbox.tool("get_pins")
        let unread = try await inbox.client.batches()
        #expect(unread.map(\.status) == [.queued, .queued])
        #expect(directory["structuredContent"] == nil)
        #expect((directory["content"] as? [JSONObject])?.count == 1)
        let chrome = try await inbox.tool("get_pins", ["batchId": "#3"])
        #expect((chrome["content"] as? [JSONObject])?.first?.string("text").contains("#button") == true)
        _ = try await inbox.call("pins", origin: "chrome-extension://example")
        _ = try await inbox.call("pins", browser, status: 403, origin: "https://example.org")
        _ = try await inbox.call("mcp", ["jsonrpc": "2.0", "method": "tools/call", "id": 1,
                                        "params": ["name": "clear_pins", "arguments": ["batchId": 3]] as JSONObject])
        #expect(try inbox.hub.store.read().pins.count == 2)
    }

    @Test func shortCodeAndDeepLink() async throws {
        let inbox = try await TestInbox()
        defer { inbox.hub.stop() }
        let minted = try await inbox.call("pair/code", [:])
        let code = minted.string("code")
        #expect(code.count == 7)
        #expect(minted["expiresInMs"] as? Int == 300000)
        let address = try #require(inbox.url.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        let url = try #require(URL(string: "foveo://pair?url=\(address)&code=\(code.lowercased())"))
        let link = try PairLink(url)
        _ = try await inbox.call("pair/redeem", ["code": code], status: 403, auth: nil, origin: "https://example.org")
        var saved: String?
        _ = try await link.connect { url, token in saved = url == inbox.url ? token : nil }
        #expect(try await inbox.acceptsDeviceToken(try #require(saved)))
        _ = try await inbox.call("pair/redeem", ["code": code], status: 401, auth: nil)
        for attempt in 2...6 {
            _ = try await inbox.call("pair/redeem", ["code": "BAD-BAD"], status: attempt < 5 ? 401 : 429, auth: nil)
        }
        let pair = try await inbox.client.browserPairURL()
        let (page, _) = try await BridgeClient.session.data(from: pair)
        #expect(String(decoding: page, as: UTF8.self).contains("data-foveo-pair=\"1\""))
        let html = String(decoding: page, as: UTF8.self)
        #expect(html.contains("Pair Browser in Foveo"))
        #expect(!html.contains("Pair Chrome"))
        #expect(!html.contains("retryCommand") && !html.contains("escapedUrl"))
        let nonce = try #require(pair.fragment)
        _ = try await inbox.call("pair/redeem", ["nonce": nonce], status: 403, auth: nil)
        _ = try await inbox.call("pair/redeem", ["nonce": nonce], status: 403, auth: nil, origin: "http://localhost:1")
        let browser = try await inbox.call("pair/redeem", ["nonce": nonce], auth: nil, origin: "chrome-extension://example")
        #expect(try await inbox.acceptsDeviceToken(browser.string("token")))
        _ = try await inbox.call("pair/redeem", ["nonce": nonce], status: 401, auth: nil, origin: inbox.url.absoluteString)
    }

    @MainActor @Test func pairBrowserHandsLinkToDefaultBrowserAndReportsErrors() async throws {
        Outside.makeInert()
        let inbox = try await TestInbox()
        var stopped = false
        defer { if !stopped { inbox.hub.stop() } }

        let preferences = try TestPreferences.make()
        defer { preferences.remove() }
        let setup = BridgeSetup(saved: inbox.url.absoluteString)
        await setup.pairBrowser(defaults: preferences.defaults) { _ in
            Issue.record("Disconnected setup opened a browser link")
            return false
        }
        #expect(setup.notice == nil)

        setup.connected = true
        setup.client = inbox.client
        await setup.pairBrowser()
        #expect(Outside.blocked.last == "pair-browser")
        #expect(setup.notice == nil)

        // A failed copy must leave first-time pairing available.
        await setup.copyPairLink(defaults: preferences.defaults) { _ in false }
        #expect(setup.notice == "Couldn’t copy the pairing link. Try again.")
        #expect(preferences.defaults.string(forKey: BrowserLink.key) == nil)

        var opened: URL?
        await setup.pairBrowser(defaults: preferences.defaults) { url in
            opened = url
            return true
        }
        #expect(BrowserLink.read(preferences.defaults.string(forKey: BrowserLink.key))?.hub == inbox.url.absoluteString)
        let link = try #require(opened)
        #expect(link.path == "/pair")
        #expect(setup.notice == "Finish in the browser tab that just opened. The link works for five minutes.")
        let nonce = try #require(link.fragment)
        let record = try #require(preferences.defaults.string(forKey: BrowserLink.key))
        let receipt = try #require(BrowserLink.read(record)?.receipt)
        #expect(!record.contains(nonce))
        #expect(try await inbox.client.browserStatus(receipt) == .pending)
        let redeemed = try await inbox.call("pair/redeem", ["nonce": nonce], auth: nil, origin: "chrome-extension://example")
        #expect(try await inbox.client.browserStatus(receipt) == .redeemed)
        #expect(try await inbox.acceptsDeviceToken(redeemed.string("token")))
        #expect(try await inbox.client.browserStatus(receipt) == .verified)

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        preferences.defaults.removeObject(forKey: BrowserLink.key)
        await setup.copyPairLink(defaults: preferences.defaults) { Clipboard.write(string: $0, to: board) }
        #expect(setup.notice == "Pairing link copied. Paste it into your browser within five minutes.")
        #expect(BrowserLink.read(preferences.defaults.string(forKey: BrowserLink.key))?.hub == inbox.url.absoluteString)
        let text = try #require(board.string(forType: .string))
        let copiedNonce = try #require(URL(string: text)?.fragment)
        let next = try #require(preferences.defaults.string(forKey: BrowserLink.key))
        let check = setup.browser
        // Hold the real response while Settings switches to a new, unused link.
        await check.refresh(hub: setup.saved, record: record, base: inbox.url) { id in
            let delayed = try await inbox.client.browserStatus(id)
            await check.refresh(hub: setup.saved, record: next, client: inbox.client)
            return delayed
        }
        #expect(check.status(hub: setup.saved, record: next, online: true) == .pending)
        #expect(check.status(hub: setup.saved, record: next, online: false) == .offline)
        #expect(check.status(hub: "https://other.example.test", record: next, online: true) == .otherHub(inbox.url.absoluteString))
        let copied = try await inbox.call("pair/redeem", ["nonce": copiedNonce], auth: nil, origin: "chrome-extension://example")
        #expect(try await inbox.acceptsDeviceToken(copied.string("token")))

        await setup.pairBrowser(defaults: preferences.defaults) { _ in false }
        #expect(setup.notice == "Couldn’t open your browser. Check your Hub connection and try again.")

        inbox.hub.stop()
        stopped = true
        setup.notice = nil
        await setup.pairBrowser(defaults: preferences.defaults) { _ in
            Issue.record("Unreachable inbox opened a browser link")
            return false
        }
        #expect(setup.notice == "Couldn’t create a pairing link. Check your Hub connection and try again.")
    }

    @Test func pairBrowserUsesDefaultBrowserAndNeverForcesChrome() throws {
        let sourcesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/FoveoKit", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: sourcesDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)

        var bridgeSetupSource: String?
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(!text.contains("com.google.Chrome"), "Forced Chrome bundle ID found in \(file.lastPathComponent)")
            #expect(!text.contains("openPreferringChrome"), "Chrome-forcing helper found in \(file.lastPathComponent)")
            if file.lastPathComponent == "BridgeSetup.swift" {
                bridgeSetupSource = text
            }
        }
        let setupText = try #require(bridgeSetupSource)
        #expect(setupText.contains("await pairBrowser(open: NSWorkspace.shared.open)"))
    }

    @Test func preservesAnExistingCLITokenAndUnnumberedShots() async throws {
        let folder = try TempFolder()
        let hub = LocalHub(directory: folder.url)
        let prior = try randomHex(12)
        try JSONEncoder().encode(["token": prior, "createdAt": Date().ISO8601Format()]).write(to: hub.store.config)
        let base = try await hub.start()
        defer { hub.stop() }
        let client = try BridgeClient(url: base, manualToken: prior)
        try await client.verifyLocalBridge()
        try await client.checkHealth()
        let shot = Shot(url: try picture(folder, "shot", note: ""))
        let rendered = try DesktopBatch([.init(shot)], note: "")
        let frame = ["screenshotDataUrl": rendered.captures[0].screenshotDataUrl]
        let reply = try hub.store.submit(["source": "desktop", "captures": [frame, frame], "batchNote": "Stack"])
        #expect(reply.string("batchId") == "#1")
        let view = try hub.store.read().matching(["status": "open"])
        #expect(view.captures.count == 2)
        #expect(view.pins.isEmpty)
        #expect(view.batches["#1"]?.string("shotStatus") == "open")
        _ = try hub.store.resolve(["batchId": "1"])
        #expect(try hub.store.read().matching([:]).captures.isEmpty)
        let raw = #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#
        let data = try #require(try await client.relay(raw))
        #expect(String(decoding: data, as: UTF8.self).contains("get_pins"))
    }

    @Test func pairingValidationAndExpiration() throws {
        let valid = "foveo://pair?url=https%3A%2F%2Fexample.org&code=F7K-29M"
        #expect(try PairLink(#require(URL(string: valid))).url.host == "example.org")
        for invalid in [valid + "&token=ignored", valid + "&code=ABCDEF", valid + "#ignored",
                        valid.replacingOccurrences(of: "https", with: "http"),
                        valid.replacingOccurrences(of: "F7K-29M", with: UUID().uuidString),
                        valid.replacingOccurrences(of: "example.org", with: "example.org%3Ftoken%3Dprivate")] {
            let url = try #require(URL(string: invalid))
            #expect(throws: (any Error).self) { try PairLink(url) }
        }
        let date = Date()
        var manager = HubPairing()
        let code = manager.createCode(now: date).string("code")
        let nonceValid = try manager.createNonce(now: date)
        let validOk = manager.consumeNonce(nonceValid, now: date.addingTimeInterval(299))
        #expect(validOk)
        let nonceExpired = try manager.createNonce(now: date)
        let expiredOk = manager.consumeNonce(nonceExpired, now: date.addingTimeInterval(301))
        #expect(!expiredOk)
        #expect(manager.consumeCode(code, now: date.addingTimeInterval(301)) == 401)
    }

    @Test func pairDeviceMCPToolAndExpiredNonceMessage() async throws {
        let inbox = try await TestInbox()
        defer { inbox.hub.stop() }
        let result = try await inbox.tool("pair_device", [:])
        let info = try #require(result["structuredContent"] as? JSONObject)
        let pairUrl = info.string("pairUrl")
        #expect(info["expiresInMs"] as? Int == 300_000)
        let url = try #require(URL(string: pairUrl))
        #expect(url.path == "/pair")
        let nonce = try #require(url.fragment)
        let redeemed = try await inbox.call("pair/redeem", ["nonce": nonce], auth: nil, origin: "chrome-extension://example")
        #expect(try await inbox.acceptsDeviceToken(redeemed.string("token")))
        let expired = try await inbox.call("pair/redeem", ["nonce": nonce], status: 401, auth: nil, origin: "chrome-extension://example")
        #expect(expired.string("error") == "Pairing link expired")
    }

    @Test func hubRequestSupportsChunkedBodiesAndDuplicateNonAuthHeaders() throws {
        let chunked = HubRequest()
        let raw = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:47832\r\nAccept: application/json\r\nAccept: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n11\r\n{\"jsonrpc\":\"2.0\",\r\n10\r\n\"method\":\"ping\"}\r\n0\r\n\r\n"
        #expect(try chunked.append(Data(raw.utf8)))
        #expect(chunked.headers["accept"] == "application/json, text/event-stream")
        let body = try chunked.json()
        #expect(body.string("method") == "ping")

        let duplicateAuth = HubRequest()
        let bad = "GET /health HTTP/1.1\r\nHost: 127.0.0.1:47832\r\nAuthorization: Bearer a\r\nAuthorization: Bearer b\r\n\r\n"
        #expect(throws: (any Error).self) { _ = try duplicateAuth.append(Data(bad.utf8)) }
    }

    @Test func desktopRelayAutoLaunchesAppAndRetriesBeforeConnecting() async throws {
        let folder = try TempFolder()
        let hub = LocalHub(directory: folder.url.appendingPathComponent(".foveo"))
        let url = try await hub.start()
        defer { hub.stop() }
        let port = UInt16(try #require(url.port))
        let config = hub.store.config
        let savedConfig = try Data(contentsOf: config)
        try FileManager.default.removeItem(at: config)

        var launched = false
        let client = try await BridgeClient.connectLocalForDesktop(
            port: port,
            config: config,
            launchApp: {
                launched = true
                try? savedConfig.write(to: config)
            },
            retryDelaysMs: [20, 40]
        )
        #expect(launched)
        #expect(client.base == url)
    }

    @Test func httpSessionsPersistWithoutIdleEviction() throws {
        let folder = try TempFolder()
        let store = LocalInboxStore(directory: folder.url.appendingPathComponent(".foveo"))
        let token = try store.prepare()
        let routes = HubRoutes(port: 47832, store: store, token: token)

        let initReq = HubRequest()
        let initBody = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"cursor"}}}"#
        let initRaw = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:47832\r\nAuthorization: Bearer \(token)\r\nContent-Length: \(initBody.utf8.count)\r\n\r\n\(initBody)"
        #expect(try initReq.append(Data(initRaw.utf8)))
        let initResp = try #require(try routes.respond(to: initReq).response)
        #expect(initResp.status == 200)
        #expect(initResp.sessionID != nil)

        let healthReq = HubRequest()
        let healthRaw = "GET /health HTTP/1.1\r\nHost: 127.0.0.1:47832\r\nAuthorization: Bearer \(token)\r\n\r\n"
        #expect(try healthReq.append(Data(healthRaw.utf8)))
        let healthResp = try #require(try routes.respond(to: healthReq).response)
        let health = try #require(try JSONSerialization.jsonObject(with: healthResp.body) as? JSONObject)
        let clients = try #require(health["connectedClients"] as? [JSONObject])
        #expect(clients.map { $0.string("name") } == ["cursor"])
    }
}
