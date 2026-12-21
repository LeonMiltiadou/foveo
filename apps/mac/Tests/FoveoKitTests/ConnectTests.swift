import SwiftUI
import Testing
@testable import FoveoKit

@MainActor
struct ConnectTests {
    @Test func readinessDistinguishesConfiguredAgentBrowserAndSample() {
        Outside.makeInert()
        let setup = BridgeSetup(saved: BridgeSettings.defaultURL)
        setup.connected = true
        setup.enabled = ["Claude Code"]
        // Historical/pending link creation is NEVER live browser connectivity.
        let initial = setup.readiness(browserStatus: .pending)
        #expect(initial == ConnectReadiness(configured: true, agentConnected: false, browserConnected: false, samplePassed: false))

        // Live MCP handshake flips only agentConnected.
        setup.activeAgents = ["Claude Code"]
        let withAgent = setup.readiness(browserStatus: .redeemed)
        #expect(withAgent == ConnectReadiness(configured: true, agentConnected: true, browserConnected: false, samplePassed: false))

        // Verified Eyes delivery flips browserConnected, still without claiming samplePassed.
        let withBrowser = setup.readiness(browserStatus: .verified)
        #expect(withBrowser == ConnectReadiness(configured: true, agentConnected: true, browserConnected: true, samplePassed: false))

        // Sample verification flips samplePassed independently.
        setup.sampleState = .passed("Sample passed")
        let allGreen = setup.readiness(browserStatus: .verified)
        #expect(allGreen == ConnectReadiness(configured: true, agentConnected: true, browserConnected: true, samplePassed: true))

        // Turning Hands off does not touch Eyes browserConnected.
        setup.handsEnabled = true
        setup.handsChromeConnected = true
        setup.setHandsEnabled(false)
        #expect(!setup.handsEnabled)
        #expect(setup.readiness(browserStatus: .verified).browserConnected)
    }

    @Test func permissionDiagnosisOpensOnlyMissingPaneAndResumesAtExactStep() {
        Outside.makeInert()
        let setup = BridgeSetup(saved: BridgeSettings.defaultURL)
        var screenGranted = false
        var axGranted = false
        setup.screenRecordingCheck = { screenGranted }
        setup.accessibilityCheck = { axGranted }
        setup.handsEnabled = false
        setup.refreshPermissions()
        // With Hands off, only Screen Recording is diagnosed as missing.
        #expect(setup.missingPermissions == [.screenRecording])

        setup.openMissingPermission(.screenRecording)
        #expect(setup.resumeStep == .screenRecording)

        screenGranted = true
        setup.refreshPermissions()
        #expect(setup.missingPermissions.isEmpty)
        #expect(setup.resumeStep == nil)
        #expect(setup.notice?.contains("Screen Recording") == true)

        // Turning Hands on diagnoses missing Accessibility and refuses to run sample until granted.
        setup.setHandsEnabled(true)
        setup.refreshPermissions()
        #expect(setup.missingPermissions == [.accessibility])

        setup.runSampleTest()
        #expect(setup.resumeStep == .accessibility)
        if case .failed(let msg) = setup.sampleState {
            #expect(msg.contains("Accessibility"))
        } else {
            Issue.record("Expected sample test to diagnose missing Accessibility")
        }

        setup.openMissingPermission(.accessibility)
        #expect(setup.resumeStep == .accessibility)

        axGranted = true
        setup.refreshPermissions()
        #expect(setup.missingPermissions.isEmpty)
        #expect(setup.resumeStep == nil)
        #expect(setup.notice?.contains("Accessibility") == true)

        // Switching destination while a sample check is running discards stale completion.
        setup.setHandsEnabled(false)
        setup.connected = true
        setup.client = nil
        setup.runSampleTest()
        setup.load("https://other.example.ts.net")
        #expect(setup.sampleState == .idle)
    }

    @Test func remoteEyesPreservedWhenConnectingLocalHandsAndVersionMismatchIsNonDestructive() async {
        Outside.makeInert()
        let setup = BridgeSetup(saved: "https://studio.example.ts.net")
        setup.connected = true
        setup.handsEnabled = true
        setup.appVersionProvider = { "0.2.0" }
        setup.hubVersion = "0.1.2"
        #expect(setup.versionMismatchNote?.contains("v0.2.0") == true)
        #expect(setup.versionMismatchNote?.contains("v0.1.2") == true)
        #expect(setup.connected)
        #expect(setup.saved == "https://studio.example.ts.net")

        var opened: URL?
        let localHandsURL = URL(string: "http://127.0.0.1:47832/pair?mode=hands#0123456789abcdef0123456789abcdef")!
        await setup.connectBrowserHands(mint: { localHandsURL }, open: { opened = $0; return true })
        #expect(opened == localHandsURL)
        #expect(setup.saved == "https://studio.example.ts.net")
        #expect(setup.handsLeg == .pending)

        // Unified connectBoth refuses to run while Eyes is remote.
        var bothOpened = false
        await setup.connectBrowserBoth(mint: {
            (localHandsURL, localHandsURL, localHandsURL, nil)
        }, open: { _ in bothOpened = true; return true })
        #expect(!bothOpened)
    }

    @Test(.timeLimit(.minutes(1))) func nativeHubMintsSeparateConnectNoncesAndServesHarmlessSample() async throws {
        let inbox = try await TestInbox()
        defer { inbox.hub.stop() }
        let handsHub = HandsHub(directory: inbox.hub.store.directory, store: inbox.hub.store)
        inbox.hub.install(handsHub)

        // GET /sample serves the harmless local sample form with strict headers.
        let (sampleData, sampleResp) = try await BridgeClient.session.data(from: inbox.url.appendingPathComponent("sample"))
        let sampleHTTP = try #require(sampleResp as? HTTPURLResponse)
        #expect(sampleHTTP.statusCode == 200)
        #expect(sampleHTTP.value(forHTTPHeaderField: "X-Frame-Options") == "DENY")
        let sampleHTML = try #require(String(data: sampleData, encoding: .utf8))
        #expect(sampleHTML.contains("data-foveo-sample=\"1\""))
        #expect(sampleHTML.contains("Foveo Sample Form"))

        // Unified local Connect link mints TWO separate nonces (Eyes + Hands).
        let link = try await inbox.client.connectBothLink()
        #expect(link.url.scheme == "http" && link.url.host == "127.0.0.1" && link.url.port == inbox.url.port)
        #expect(link.url.path == "/pair" && link.url.query == "mode=connect")
        let receipt = try #require(link.receipt)
        #expect(try await inbox.client.browserStatus(receipt) == .pending)

        let fragment = try #require(link.url.fragment)
        let parts = Dictionary(uniqueKeysWithValues: fragment.split(separator: "&").compactMap { pair -> (String, String)? in
            let kv = pair.split(separator: "=", maxSplits: 1)
            return kv.count == 2 ? (String(kv[0]), String(kv[1])) : nil
        })
        let eyesNonce = try #require(parts["eyes"])
        let handsNonce = try #require(parts["hands"])
        #expect(eyesNonce != handsNonce)

        let extensionId = String(repeating: "abcdefabcdefabcd", count: 2)
        let origin = "chrome-extension://\(extensionId)"

        // Redeem Eyes leg: gets Eyes device token only; Hands nonce stays valid!
        var eyesReq = URLRequest(url: inbox.url.appendingPathComponent("pair/redeem"))
        eyesReq.httpMethod = "POST"
        eyesReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        eyesReq.setValue(origin, forHTTPHeaderField: "Origin")
        eyesReq.httpBody = try JSONSerialization.data(withJSONObject: ["nonce": eyesNonce])
        let (eyesData, eyesResp) = try await BridgeClient.session.data(for: eyesReq)
        #expect((eyesResp as? HTTPURLResponse)?.statusCode == 200)
        let eyesJSON = try #require(try JSONSerialization.jsonObject(with: eyesData) as? JSONObject)
        let eyesToken = eyesJSON.string("token")
        #expect(!eyesToken.isEmpty && !eyesToken.hasPrefix("fvh_"))

        // Eyes token cannot mint a unified connect link (admin only).
        var forbiddenReq = URLRequest(url: inbox.url.appendingPathComponent("pair/create"))
        forbiddenReq.httpMethod = "POST"
        forbiddenReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        forbiddenReq.setValue(eyesToken, forHTTPHeaderField: "X-Foveo-Token")
        forbiddenReq.httpBody = Data(#"{"mode":"connect"}"#.utf8)
        let (_, forbiddenResp) = try await BridgeClient.session.data(for: forbiddenReq)
        #expect((forbiddenResp as? HTTPURLResponse)?.statusCode == 403)

        // Redeem Hands leg independently: gets fvh_ executor token without touching Eyes!
        var handsReq = URLRequest(url: inbox.url.appendingPathComponent("v1/hands/executor/enroll"))
        handsReq.httpMethod = "POST"
        handsReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        handsReq.setValue(origin, forHTTPHeaderField: "Origin")
        handsReq.httpBody = try JSONSerialization.data(withJSONObject: ["nonce": handsNonce])
        let (handsData, handsResp) = try await BridgeClient.session.data(for: handsReq)
        #expect((handsResp as? HTTPURLResponse)?.statusCode == 201)
        let handsJSON = try #require(try JSONSerialization.jsonObject(with: handsData) as? JSONObject)
        let handsToken = handsJSON.string("token")
        #expect(handsToken.hasPrefix("fvh_"))

        // Replay of either nonce fails cleanly.
        let (_, eyesReplay) = try await BridgeClient.session.data(for: eyesReq)
        #expect((eyesReplay as? HTTPURLResponse)?.statusCode == 401)
        let (_, handsReplay) = try await BridgeClient.session.data(for: handsReq)
        #expect((handsReplay as? HTTPURLResponse)?.statusCode == 401)

        // Health reports version and Hands policy state.
        let health = try await inbox.client.health()
        #expect(health.version != nil)
        #expect(health.handsEnabled == true)
    }

    @Test func unifiedConnectViewRendersCleanlyWithinPaneBounds() throws {
        Outside.makeInert()
        let setup = BridgeSetup(saved: BridgeSettings.defaultURL)
        setup.connected = true
        setup.status = "Ready on this Mac"
        setup.agents = ["Claude Code", "Cursor"]
        setup.enabled = ["Claude Code"]
        setup.activeAgents = ["Claude Code"]
        setup.handsEnabled = true
        setup.handsChromeConnected = false
        setup.screenRecordingGranted = false
        setup.accessibilityGranted = false
        setup.sampleState = .passed("Sample passed · Eyes & Hands verified")

        let size = StudioPaneLayout.paneSize
        let host = NSHostingView(rootView: BridgeSettingsView(setup: setup)
            .frame(width: size.width)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.setFrameSize(size)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.width <= size.width)
        #expect(host.fittingSize.height <= size.height)
    }

    @Test func connectBothIgnoresStaleCompletionAfterDestinationChanges() async {
        Outside.makeInert()
        let setup = BridgeSetup(saved: BridgeSettings.defaultURL)
        setup.connected = true
        setup.handsEnabled = true
        let localURL = URL(string: "http://127.0.0.1:47832/pair?mode=connect#eyes=0123456789abcdef0123456789abcdef&hands=fedcba9876543210fedcba9876543210")!
        var opened = false
        await setup.connectBrowserBoth(mint: {
            // Simulate user switching destination while mint() is in flight.
            setup.load("https://remote.example.ts.net")
            return (localURL, localURL, localURL, UUID().uuidString)
        }, open: { _ in opened = true; return true })
        #expect(!opened)
        #expect(setup.saved == "https://remote.example.ts.net")
    }
}
