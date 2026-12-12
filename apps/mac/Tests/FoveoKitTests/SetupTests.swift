import SwiftUI
import Testing
@testable import FoveoKit

@MainActor
struct SetupTests {
    @Test func detectsLocalAgentsWithoutLaunchingThem() {
        let home = URL(fileURLWithPath: "/example")
        let files: Set<String> = ["/example/.claude", "/example/.codex", "/Applications/Cursor.app",
                                  "/example/.gemini", "/example/.codeium/windsurf",
                                  "/example/Library/Application Support/Claude", "/example/.pi"]
        #expect(BridgeSetup.detectedAgents(home: home, exists: files.contains) ==
                ["Claude Code", "Codex", "Cursor", "Gemini", "Windsurf", "Claude Desktop", "Pi"])
        #expect(BridgeSetup.detectedAgents(home: home) { _ in false }.isEmpty)
    }

    @Test func switchingModesKeepsTheSavedEndpointUntilConnectionSucceeds() throws {
        let model = BridgeSetup(saved: "https://ai.example.com")
        model.remote = false
        #expect(try model.endpoint().absoluteString == BridgeSettings.defaultURL)
        #expect(model.saved == "https://ai.example.com")
        model.remote = true
        for invalid in ["http://bridge.example.com", "https://localhost", "http://localhost:47832", "example.com"] {
            model.address = invalid
            #expect(throws: BridgeError.remoteAddress) { try model.endpoint() }
        }
        model.load("http://localhost:5050")
        #expect(!model.remote)
        #expect(try model.endpoint().port == 5050)
    }

    @Test func setupScreens() throws {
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

        try render(WelcomeView(permitted: false, login: false, setup: local) { _ in }, "welcome", width: 600, height: 640)
        try render(WelcomeView(permitted: true, login: false, setup: remote) { _ in }, "welcome-remote", width: 600, height: 640)
        try render(BridgeSettingsView(setup: local), "local", width: 494, height: 414)
        try render(BridgeSettingsView(setup: remote), "remote", width: 494, height: 414)
        local.connected = true
        local.status = "Connected"
        try render(BridgeSettingsView(setup: local), "ready", width: 494, height: 414)
        local.connected = false
        local.status = nil
        local.agents = []
        try render(WelcomeView(permitted: false, login: false, setup: local) { _ in }, "no-agents", width: 600, height: 640)
    }
}
