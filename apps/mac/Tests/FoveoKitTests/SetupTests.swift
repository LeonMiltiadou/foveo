import SwiftUI
import Testing
import Vision
@testable import FoveoKit

@MainActor
struct SetupTests {
    @Test func detectsLocalAgentsWithoutLaunchingThem() {
        let home = URL(fileURLWithPath: "/example")
        let files: Set<String> = ["/example/.claude", "/example/.codex", "/Applications/Cursor.app",
                                  "/Applications/Visual Studio Code.app", "/example/.gemini",
                                  "/example/.codeium/windsurf",
                                  "/example/Library/Application Support/Claude", "/example/.pi"]
        #expect(BridgeSetup.detectedAgents(home: home, exists: files.contains) ==
                ["Claude Code", "Codex", "Cursor", "VS Code", "Gemini", "Windsurf", "Claude Desktop", "Pi"])
        #expect(BridgeSetup.detectedAgents(home: home) { _ in false }.isEmpty)
    }

    @Test func onlyOnlineUnsharedMachinesInTheTailnetAreCandidates() {
        let data = Data("""
        {"Self":{"UserID":41,"DNSName":"me.example.ts.net."},"Peer":{
          "a":{"Online":true,"UserID":41,"DNSName":"studio.example.ts.net."},
          "b":{"Online":false,"UserID":41,"DNSName":"sleeping.example.ts.net."},
          "c":{"Online":true,"ShareeNode":true,"UserID":42,"DNSName":"guest.example.ts.net."},
          "d":{"Online":true,"UserID":41,"DNSName":"bad.example/path"},
          "e":{"Online":true,"UserID":41,"DNSName":"me.example.ts.net."}}}
        """.utf8)
        #expect(NearbyMachine.tailscale(data).map(\.address.absoluteString) ==
                ["https://studio.example.ts.net", "https://studio.example.ts.net:8443",
                 "https://studio.example.ts.net:47832"])
        #expect(NearbyMachine.tailscale(Data()).isEmpty)
    }

    @Test func discoveryUsesMagicDNSInsteadOfOwnerForTaggedAndTeamMachines() {
        let data = Data("""
        {"Self":{"UserID":41,"DNSName":"Me.Example.ts.net."},"Peer":{
          "a":{"Online":true,"UserID":99,"Tags":["tag:studio"],"DNSName":"tagged.example.ts.net."},
          "b":{"Online":true,"UserID":42,"DNSName":"team.example.ts.net"},
          "c":{"Online":true,"ShareeNode":true,"Tags":["tag:studio"],"DNSName":"shared.example.ts.net."},
          "d":{"Online":true,"UserID":41,"DNSName":"same-owner.foreign.ts.net."},
          "e":{"Online":true,"DNSName":"other.sub.example.ts.net."},
          "f":{"Online":true,"DNSName":"me.example.ts.net"},
          "g":{"Online":true,"DNSName":"other.notexample.ts.net."},
          "h":{"Online":false,"Tags":["tag:studio"],"DNSName":"offline.example.ts.net."}}}
        """.utf8)
        let peers = NearbyMachine.tailscale(data)
        #expect(Set(peers.map(\.id)) == ["tagged.example.ts.net", "team.example.ts.net"])
        #expect(peers.count == 6)
        #expect(peers.allSatisfy { $0.address.scheme == "https" && [443, 8443, 47832].contains($0.address.port ?? 443) })
        let missing = Data(#"{"Self":{},"Peer":{"a":{"Online":true,"DNSName":"unknown.example.ts.net."}}}"#.utf8)
        #expect(NearbyMachine.tailscale(missing).isEmpty)
    }

    @Test func verifiedEndpointsPreferStandardHTTPSRegardlessOfArrivalOrder() throws {
        let data = Data("""
        {"Self":{"DNSName":"me.example.ts.net."},"Peer":{
          "a":{"Online":true,"DNSName":"studio.example.ts.net."}}}
        """.utf8)
        let peers = NearbyMachine.tailscale(data)
        #expect(peers.map { $0.address.port ?? 443 } == [443, 8443, 47832])
        let standard = try #require(peers.first)
        #expect(standard.address.port == nil)
        #expect(try BridgeClient.endpoint(standard.address.absoluteString).absoluteString == "https://studio.example.ts.net")
        for start in peers.indices {
            let discovery = PeerDiscovery()
            for candidate in peers[start...].reversed() { discovery.recordAvailable(candidate) }
            for candidate in peers[start...] { discovery.recordAvailable(candidate) }
            #expect(discovery.machines == [peers[start]])
        }
    }

    @Test func bonjourTriesAdvertisedPortAndUniqueHTTPSAlternatives() {
        let custom = NearbyMachine.bonjour("studio.local.", advertisedPort: 9999)
        #expect(custom.map { $0.address.port ?? 443 } == [9999, 443, 8443])
        #expect(custom.allSatisfy { $0.address.scheme == "https" })
        let common = NearbyMachine.bonjour("studio.local.", advertisedPort: 8443)
        #expect(common.map(\.address.absoluteString) ==
                ["https://studio.local:8443", "https://studio.local"])
    }

    @Test func inertDiscoveryDoesNotStartBrowsing() async {
        Outside.makeInert()
        let discovery = PeerDiscovery()
        await discovery.run()
        #expect(Outside.blocked.last == "peer-discovery")
        #expect(discovery.machines.isEmpty)
    }

    @Test func switchingModesKeepsTheSavedEndpointUntilConnectionSucceeds() throws {
        let model = BridgeSetup(saved: "https://ai.example.com")
        model.connected = true
        model.code = "F7K-29M"
        model.remote = false
        #expect(!model.connected && model.code.isEmpty)
        #expect(try model.endpoint().absoluteString == BridgeSettings.defaultURL)
        #expect(model.saved == "https://ai.example.com")
        model.remote = true
        #expect(try model.endpoint().absoluteString == model.saved)
        for invalid in ["http://bridge.example.com", "https://localhost", "http://localhost:47832", "example.com"] {
            model.address = invalid
            #expect(throws: BridgeError.remoteAddress) { try model.endpoint() }
        }
        model.load("http://localhost:5050")
        #expect(!model.remote)
        #expect(try model.endpoint().port == 5050)
    }

    @Test func automaticSetupOnlyClearsARejectedLocalOverrideAfterConnecting() async throws {
        let local = BridgeSetup(saved: BridgeSettings.defaultURL)
        var writes = 0
        let persist: (URL, String?) -> Void = { url, replacement in
            #expect(url.absoluteString == BridgeSettings.defaultURL)
            #expect(replacement == "")
            writes += 1
        }
        let read: (URL) -> String = { _ in UUID().uuidString }
        await local.check(.refresh, read: read, connect: { _, value in
            #expect(!value.isEmpty)
            throw BridgeError.unauthorized
        }, persist: persist)
        #expect(local.rejectedLocalURL?.absoluteString == BridgeSettings.defaultURL)
        await local.check(.useAutomatic, read: read, connect: { _, value in
            #expect(value.isEmpty)
            throw BridgeError.unreachable
        }, persist: persist)
        #expect(writes == 0)
        #expect(!local.connected)
        await local.check(.useAutomatic, read: read, connect: { _, value in
            #expect(value.isEmpty)
            return 1
        }, persist: persist)
        #expect(local.connected && local.rejectedLocalURL == nil)
        #expect(writes == 1)
        local.load("https://ai.example.com")
        await local.check(.useAutomatic, read: read, connect: { _, _ in 0 }, persist: persist)
        #expect(writes == 1)
    }

    @Test func failedAndOutdatedHealthChecksDoNotResetHandshakeState() async {
        let setup = BridgeSetup(saved: BridgeSettings.defaultURL)
        setup.enabled = ["Cursor"]
        setup.connected = true
        await setup.pollHandshakes { ["cursor-ide"] }
        #expect(setup.agentStatus("Cursor") == "Connected")
        await setup.pollHandshakes { throw BridgeError.unreachable }
        #expect(setup.activeAgents == ["Cursor"])
        #expect(setup.agentStatus("Cursor") == "Status unavailable")
        await setup.pollHandshakes {
            setup.load(BridgeSettings.defaultURL)
            setup.connected = true
            return ["Cursor"]
        }
        #expect(setup.activeAgents.isEmpty)
        await setup.pollHandshakes { ["Cursor"] }
        #expect(setup.agentStatus("Cursor") == "Connected")
    }

    @Test func receiptOutageKeepsTheLastPromptUntilAValidResponse() async {
        let activity = InboxActivity()
        let receipt = BatchSummary(batchId: "#1", status: .queued, readBy: nil, readAt: nil,
                                   prompt: "Check layout", pinCount: 1, createdAt: Date().ISO8601Format())
        await activity.refreshReceipts { [receipt] }
        await activity.refreshReceipts { throw BridgeError.unreachable }
        #expect(activity.receiptsUnavailable && activity.recent.first?.prompt == receipt.prompt)
        await activity.refreshReceipts { [] }
        #expect(!activity.receiptsUnavailable && activity.recent.isEmpty)
    }

    @Test func pairBrowserCardLabelsRenderedOnScreen() throws {
        Outside.makeInert()
        let preferences = try TestPreferences.make()
        defer { preferences.remove() }
        let defaults = preferences.defaults
        let lines = try connectionLabels(defaults)
        #expect(lines.contains("Browser Extension"))
        #expect(lines.contains("Pair Browser"))
        #expect(!lines.contains("Foveo for Chrome"))
        #expect(!lines.contains("Pair Chrome"))
        #expect(lines.contains("Built-in Hub"))
        #expect(!lines.contains { $0.localizedCaseInsensitiveContains("bridge") || $0.localizedCaseInsensitiveContains("daemon") })

        // Reopen Settings with the preference written by previous releases, even for an unused link.
        defaults.set(BridgeSettings.defaultURL, forKey: "chrome.pairedHub")
        let reopened = try connectionLabels(defaults)
        #expect(reopened.contains("Browser Extension"))
        #expect(reopened.contains { $0.contains("Browser not verified") })
        #expect(reopened.contains("Pair Browser"))
        #expect(reopened.contains("Copy Link"))
        #expect(reopened.contains("Check"))

        let switched = try connectionLabels(defaults, hub: "https://studio.example.test")
        #expect(switched.contains("Pair Browser"))
        #expect(switched.contains { $0.contains("Last link was for This Mac") })
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" &&
                       ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted"),
          .timeLimit(.minutes(2)))
    func browserDeliveryInSettings() async throws {
        Outside.makeInert()
        let inbox = try await TestInbox()
        defer { inbox.hub.stop() }
        let preferences = try TestPreferences.make()
        defer { preferences.remove() }
        let defaults = preferences.defaults
        let setup = BridgeSetup(saved: inbox.url.absoluteString)
        setup.connected = true
        setup.client = inbox.client
        var opened: URL?
        await setup.pairBrowser(defaults: defaults) { opened = $0; return true }
        guard let link = opened, link.host == "127.0.0.1" else {
            Issue.record("No local browser link")
            return
        }
        let record = try #require(defaults.string(forKey: BrowserLink.key))
        await setup.browser.refresh(hub: setup.saved, record: record, client: inbox.client)
        let pending = try connectionLabels(defaults, hub: setup.saved, using: setup, proof: "pending")
        #expect(pending.contains { $0.contains("Waiting for browser") })
        // Preserve the original receipt while another profile's invitation remains unused.
        let copied = try TestPreferences.make()
        defer { copied.remove() }
        await setup.copyPairLink(defaults: copied.defaults) { _ in true }
        let unused = try #require(copied.defaults.string(forKey: BrowserLink.key))
        let legacy = try await inbox.call("pair/create", [:], status: 201)
        let other = try await TestInbox()
        defer { other.hub.stop() }
        let elsewhere = try await other.client.browserLink()
        let invitations = [link.absoluteString, legacy.string("pairUrl"), elsewhere.url.absoluteString]
        let process = Process()
        process.currentDirectoryURL = DevApp.root.appendingPathComponent("../..").standardizedFileURL
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", "--experimental-strip-types", "tests/e2e/native-browser.mjs"]
        process.environment = ProcessInfo.processInfo.environment.merging(["FOVEO_E2E_HEADLESS": "1"]) { _, new in new }
        let input = Pipe()
        process.standardInput = input
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        input.fileHandleForWriting.write(try JSONEncoder().encode(invitations))
        try input.fileHandleForWriting.close()
        let until = Date().addingTimeInterval(90)
        while process.isRunning && Date() < until { try await Task.sleep(for: .milliseconds(50)) }
        try #require(!process.isRunning)
        try #require(process.terminationStatus == 0)
        try await verifyBooking(inbox, other: other)
        await setup.browser.refresh(hub: setup.saved, record: unused, client: inbox.client)
        #expect(setup.browser.status(hub: setup.saved, record: unused, online: true) == .pending)
        #expect(setup.browser.status(hub: setup.saved, record: setup.saved, online: true) == .unavailable)
        setup.clearBrowserNotice()
        let result = try await inbox.tool("get_pins", ["batchId": "#1", "includeScreenshot": true])
        let content = try #require(result["content"] as? [JSONObject])
        let noted = content.contains { $0.string("text").contains("Move the plan button beside its heading") }
        let marked = content.contains { $0.string("type") == "image" && $0.string("data").count > 5000 }
        try #require(noted && marked)
        print("Browser delivery verified through native MCP")
        let receipt = try #require(BrowserLink.read(record)?.receipt)
        let wire = try await inbox.call("pair/status", ["browserReceipt": receipt])
        #expect(wire.string("state") == "sent")
        #expect(wire.string("batchId") == "#1")
        #expect(wire["receivedAtMs"] is NSNumber)
        let decoded = try await inbox.client.browserStatus(receipt)
        if case .sent("#1", let date) = decoded {
            #expect(abs(date.timeIntervalSinceNow) < 120)
        } else {
            Issue.record("Unexpected delivery state: \(decoded.title)")
        }
        await setup.browser.refresh(hub: setup.saved, record: record, client: inbox.client)
        let labels = try connectionLabels(defaults, hub: setup.saved, using: setup, proof: "delivered")
        #expect(labels.contains { $0.contains("Browser pin received") })

        let activity = InboxActivity()
        activity.destination = setup.saved
        activity.online = true
        await activity.browser.refresh(hub: setup.saved, record: record, client: inbox.client)
        let status = activity.browser.status(hub: setup.saved, record: record, online: activity.online)
        guard case .sent("#1", _) = status else {
            Issue.record("Studio did not find the browser batch after reopening")
            return
        }
        let card = HubCard(status: HubStatus(activity), browser: status)
            .frame(width: StudioRail.width - 20)
        let studio = try renderLabels(card, size: CGSize(width: StudioRail.width, height: 150), proof: "studio")
        #expect(studio.joined(separator: " ").contains("Browser pin received"))
    }

    private func verifyBooking(_ inbox: TestInbox, other: TestInbox) async throws {
        let expected = try await inbox.client.batches()
        let elsewhere = try await other.client.batches()
        #expect(expected.count == 2 && expected.allSatisfy { $0.pinCount == 1 })
        #expect(elsewhere.isEmpty)
        let localDevices = try await inbox.call("devices")
        let otherDevices = try await other.call("devices")
        #expect((localDevices["devices"] as? [JSONObject])?.count == 2)
        #expect((otherDevices["devices"] as? [JSONObject])?.count == 1)

        let result = try await inbox.tool("get_pins", ["batchId": "#2", "includeScreenshot": true])
        let info = try #require(result["structuredContent"] as? JSONObject)
        let pins = try #require(info["pins"] as? [JSONObject])
        try #require(pins.count == 1)
        #expect(pins[0].string("note") == "Show the time zone here")
        let element = try #require(pins[0]["element"] as? JSONObject)
        #expect(element.string("selector") == "#choose")
        #expect(element.string("text") == "Choose a time")
        let content = try #require(result["content"] as? [JSONObject])
        let images = content.filter { $0.string("mimeType") == "image/png" }
        try #require(images.count == 1)
        let data = try #require(Data(base64Encoded: images[0].string("data")))
        let png = try #require(NSBitmapImageRep(data: data))
        try #require(png.pixelsWide >= 800 && png.pixelsHigh >= 500)
        // The unmarked fixture contains only white, black and blue. Check for the
        // numbered coral marker at the chosen point on the blue button.
        var coral = 0
        for y in 155...181 {
            for x in 155...181 {
                let px = x * png.pixelsWide / 1280
                let py = y * png.pixelsHigh / 820
                guard let color = png.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) else { continue }
                if color.redComponent > 0.75 && color.greenComponent < 0.5 && color.blueComponent < 0.5 { coral += 1 }
            }
        }
        #expect(coral > 100)
    }

    private func connectionLabels(_ defaults: UserDefaults, hub: String = BridgeSettings.defaultURL,
                                  using model: BridgeSetup? = nil, proof: String? = nil) throws -> [String] {
        let setup = model ?? BridgeSetup(saved: hub)
        setup.connected = true
        if setup.usingLocal { setup.status = "Ready on this Mac" }

        let view = BridgeSettingsView(setup: setup).defaultAppStorage(defaults)
        return try renderLabels(view, size: CGSize(width: 494, height: 600), proof: proof)
    }

    private func renderLabels(_ view: some View, size: CGSize, proof: String?) throws -> [String] {
        let host = NSHostingView(rootView: view
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.displayScale, 2))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2),
                                                pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                                                samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        host.cacheDisplay(in: CGRect(origin: .zero, size: size), to: rep)
        let cgImage = try #require(rep.cgImage)
        if let proof, let output = ProcessInfo.processInfo.environment["FOVEO_INBOX_PROOFS"] {
            let png = try #require(rep.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: output).appendingPathComponent("browser-\(proof).png"))
        }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }

    @Test func setupScreens() async throws {
        Outside.makeInert()
        let local = BridgeSetup(saved: BridgeSettings.defaultURL)
        #expect(!local.remote)
        local.agents = ["Claude Code", "Codex", "Cursor"]
        let remote = BridgeSetup(saved: "https://ai.example.com")
        #expect(remote.remote && remote.token.isEmpty)
        #expect(BridgeSetup.isLocal("http://localhost:47832"))
        #expect(!BridgeSetup.isLocal("https://localhost.example.com"))

        func render<V: View>(_ view: V, _ name: String, width: CGFloat, height: CGFloat) throws {
            let host = NSHostingView(rootView: view.frame(width: width).background(Color(nsColor: .windowBackgroundColor)))
            host.setFrameSize(NSSize(width: width, height: height))
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.width <= width)
            #expect(host.fittingSize.height <= height)
            guard let dir = ProcessInfo.processInfo.environment["FOVEO_RENDERS"] else { return }
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let data = try #require(rep.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
        }

        try render(WelcomeView(permitted: false, login: false, requestedPermission: true, loginFailed: true) {},
                   "welcome-recovery", width: WelcomeWindow.size.width, height: WelcomeWindow.size.height)
        ScreenCapturePermission.relaunch(resumeWelcome: true)
        #expect(Outside.blocked.last == "relaunch")
        try render(WelcomeView(permitted: false, login: false) {}, "welcome", width: WelcomeWindow.size.width, height: WelcomeWindow.size.height)
        try render(WelcomeView(permitted: true, login: false) {}, "welcome-remote", width: WelcomeWindow.size.width, height: WelcomeWindow.size.height)
        try render(BridgeSettingsView(setup: local), "local", width: StudioPaneLayout.paneSize.width, height: StudioPaneLayout.paneSize.height)
        try render(BridgeSettingsView(setup: remote), "remote", width: StudioPaneLayout.paneSize.width, height: StudioPaneLayout.paneSize.height)
        await local.check(.refresh, read: { _ in UUID().uuidString },
                          connect: { _, _ in throw BridgeError.unauthorized }, persist: { _, _ in Issue.record("Unexpected save") })
        try render(BridgeSettingsView(setup: local), "recovery", width: StudioPaneLayout.paneSize.width, height: StudioPaneLayout.paneSize.height)
        await local.check(.refresh, read: { _ in UUID().uuidString },
                          connect: { _, _ in throw BridgeError.unreachable }, persist: { _, _ in Issue.record("Unexpected save") })
        try render(BridgeSettingsView(setup: local), "offline", width: StudioPaneLayout.paneSize.width, height: StudioPaneLayout.paneSize.height)
        local.connected = true
        local.status = "Ready on this Mac"
        local.enabled = ["Claude Code", "Cursor"]
        local.agents = ["Claude Code", "Codex", "Cursor", "Gemini"]
        try render(WelcomeView(permitted: true, login: false) {}, "welcome-ready", width: WelcomeWindow.size.width, height: WelcomeWindow.size.height)
        try render(BridgeSettingsView(setup: local), "ready", width: StudioPaneLayout.paneSize.width, height: StudioPaneLayout.paneSize.height)
        local.connected = false
        local.status = nil
        local.agents = []
        try render(WelcomeView(permitted: false, login: false) {}, "no-agents", width: WelcomeWindow.size.width, height: WelcomeWindow.size.height)
    }
}
