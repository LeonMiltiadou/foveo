import Foundation
import Testing
@testable import FoveoKit

struct AgentConnectorTests {
    @Test(arguments: AgentConnector.Agent.allCases)
    func toggle(_ agent: AgentConnector.Agent) throws {
        let home = try TempFolder()
        defer { withExtendedLifetime(home) {} }
        let binary = home.url.appendingPathComponent("Foveo.app/Contents/MacOS/foveo-mcp")
        let connector = AgentConnector(homeURL: home.url, executable: binary)
        let file = home.url.appendingPathComponent(agent.config)
        let original = agent == .codex ? """
        # Keep these comments
        model = "example"
        [mcp_servers.other]
        command = "other"
        args = [
          "one",
          "two"
        ]
        [projects."test"]
        trust_level = "trusted"

        """ : #"{"other":42,"mcpServers":{"other":{"command":"other"}}}"#
        try PrivateFile.write(Data(original.utf8), to: file)
        let token = UUID().uuidString
        #expect(connector.detected(exists: { $0 == file.path }).contains(agent))
        try connector.set(agent, enabled: true, token: token)
        #expect(connector.configured(agent, token: token))
        let first = try Data(contentsOf: file)
        try connector.set(agent, enabled: true, token: token)
        let same = try Data(contentsOf: file) == first
        #expect(same)
        if let root = agent.skillRoot {
            let skill = home.url.appendingPathComponent(root + "/skills/foveo/SKILL.md")
            #expect(try String(contentsOf: skill, encoding: .utf8).contains("get_pins"))
        }
        if agent == .codex {
            let block = String(decoding: first, as: UTF8.self)
            let correct = block.hasPrefix(original) && block.contains("[mcp_servers.foveo]") &&
                block.contains("http_headers = { \"X-Foveo-Token\" = \"\(token)\" }") &&
                block.contains("url = \"\(BridgeSettings.defaultURL)/mcp\"")
            #expect(correct)
        } else {
            let config = try #require(JSONSerialization.jsonObject(with: first) as? JSONObject)
            let servers = try #require(config["mcpServers"] as? JSONObject)
            let entry = try #require(servers["foveo"] as? JSONObject)
            if agent == .desktop {
                #expect(entry.count == 1)
                #expect(entry.string("command") == binary.path)
                #expect((servers["other"] as? JSONObject)?.string("command") == "other")
            } else {
                let key = agent == .gemini ? "httpUrl" : ([.windsurf, .antigravity].contains(agent) ? "serverUrl" : "url")
                #expect(entry.string(key) == BridgeSettings.defaultURL + "/mcp")
                let correct = (entry["headers"] as? [String: String])?["X-Foveo-Token"] == token
                #expect(correct)
            }
        }
        try connector.set(agent, enabled: false, token: token)
        try connector.set(agent, enabled: false, token: token)
        #expect(!connector.configured(agent, token: token))
        let result = try Data(contentsOf: file)
        if agent == .codex {
            #expect(String(decoding: result, as: UTF8.self) == original)
        } else {
            let config = try #require(JSONSerialization.jsonObject(with: result) as? NSDictionary)
            let initial = try #require(JSONSerialization.jsonObject(with: Data(original.utf8)) as? NSDictionary)
            #expect(config == initial)
        }
    }

    @Test func keepsCustomSkillAndRejectsMalformedConfig() throws {
        let home = try TempFolder()
        let connector = AgentConnector(homeURL: home.url)
        let config = home.url.appendingPathComponent(".claude.json")
        let skill = home.url.appendingPathComponent(".claude/skills/foveo/SKILL.md")
        try PrivateFile.write(Data("custom".utf8), to: skill)
        let token = UUID().uuidString
        try connector.set(.claude, enabled: true, token: token)
        #expect(try String(contentsOf: skill, encoding: .utf8) == "custom")
        for bad in ["{", "[]", #"{"mcpServers":"keep"}"#] {
            try Data(bad.utf8).write(to: config)
            #expect(throws: (any Error).self) { try connector.set(.claude, enabled: true, token: token) }
            #expect(try String(contentsOf: config, encoding: .utf8) == bad)
        }
    }
}
