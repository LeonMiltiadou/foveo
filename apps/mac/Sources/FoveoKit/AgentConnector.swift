import Foundation

struct AgentConnector {
    enum Agent: String, CaseIterable, Identifiable {
        case claude = "Claude Code", codex = "Codex", cursor = "Cursor", gemini = "Gemini"
        case antigravity = "Antigravity", windsurf = "Windsurf", desktop = "Claude Desktop", pi = "Pi"
        var id: Self { self }

        var config: String {
            switch self {
            case .claude: ".claude.json"
            case .codex: ".codex/config.toml"
            case .cursor: ".cursor/mcp.json"
            case .gemini: ".gemini/settings.json"
            case .antigravity: ".gemini/antigravity/mcp_config.json"
            case .windsurf: ".codeium/windsurf/mcp_config.json"
            case .desktop: "Library/Application Support/Claude/claude_desktop_config.json"
            case .pi: ".pi/agent/mcp.json"
            }
        }

        var skillRoot: String? {
            switch self {
            case .claude: ".claude"
            case .codex: ".codex"
            case .cursor: ".cursor"
            case .gemini: ".gemini"
            case .antigravity: ".gemini/config"
            case .windsurf: ".codeium/windsurf"
            case .desktop: nil
            case .pi: ".pi/agent"
            }
        }

        var markers: [String] {
            switch self {
            case .claude: [".claude"]
            case .codex: [".codex", "/Applications/Codex.app"]
            case .cursor: [".cursor", "/Applications/Cursor.app"]
            case .gemini: [".gemini"]
            case .antigravity: [".gemini/antigravity", "/Applications/Antigravity.app"]
            case .windsurf: [".codeium/windsurf", "/Applications/Windsurf.app"]
            case .desktop: ["Library/Application Support/Claude", "/Applications/Claude.app"]
            case .pi: [".pi"]
            }
        }
    }

    let homeURL: URL
    private let skill: URL
    private let executable: URL

    init(homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
         skill: URL? = nil, executable: URL? = nil) {
        self.homeURL = homeURL
        self.skill = skill ?? InboxResources.file("SKILL.md", source: "SKILL.md")
        self.executable = executable ?? Bundle.main.executableURL?.deletingLastPathComponent()
            .appendingPathComponent("foveo-mcp") ?? URL(fileURLWithPath: "/Applications/Foveo.app/Contents/MacOS/foveo-mcp")
    }

    func detected(exists: (String) -> Bool = FileManager.default.fileExists(atPath:)) -> [Agent] {
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":")
            + ["/opt/homebrew/bin", "/usr/local/bin", homeURL.appendingPathComponent(".local/bin").path]
        let commands: [Agent: String] = [.claude: "claude", .codex: "codex", .gemini: "gemini", .pi: "pi"]
        return Agent.allCases.filter { agent in
            if ([agent.config] + agent.markers).contains(where: {
                exists($0.hasPrefix("/") ? $0 : homeURL.appendingPathComponent($0).path)
            }) { return true }
            guard let command = commands[agent] else { return false }
            return paths.contains { exists($0 + "/" + command) }
        }
    }

    private func entry(_ agent: Agent, token: String) -> JSONObject {
        let url = BridgeSettings.defaultURL + "/mcp"
        let headers = ["X-Foveo-Token": token]
        switch agent {
        case .claude, .pi: return ["type": "http", "url": url, "headers": headers]
        case .gemini: return ["httpUrl": url, "headers": headers]
        case .windsurf, .antigravity: return ["serverUrl": url, "headers": headers]
        case .desktop:
            // Claude Desktop launches local servers over stdio. Relay to the same authenticated inbox.
            return ["command": executable.path]
        case .cursor, .codex: return ["url": url, "headers": headers]
        }
    }

    func configured(_ agent: Agent, token: String) -> Bool {
        guard let existing = try? PrivateFile.read(homeURL.appendingPathComponent(agent.config)) else { return false }
        if agent == .codex {
            return (try? CodexConfig(existing).contains(token: token)) == true
        }
        guard let root = try? JSONSerialization.jsonObject(with: existing) as? JSONObject,
              let servers = root["mcpServers"] as? JSONObject, let current = servers["foveo"] as? NSDictionary else { return false }
        return current.isEqual(to: entry(agent, token: token))
    }

    func set(_ agent: Agent, enabled: Bool, token: String) throws {
        let url = homeURL.appendingPathComponent(agent.config)
        let original = try PrivateFile.read(url)
        guard enabled || original != nil else { return }
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil,
              !enabled || (token.count >= 16 && token.rangeOfCharacter(from: .controlCharacters) == nil)
        else { throw InboxError.invalid }
        let changed: Data
        if agent == .codex {
            changed = try CodexConfig(original ?? Data()).setting(enabled ? token : nil)
        } else {
            var root = JSONObject()
            if let original, !original.isEmpty {
                guard let parsed = try JSONSerialization.jsonObject(with: original) as? JSONObject,
                      parsed["mcpServers"] == nil || parsed["mcpServers"] is JSONObject else { throw InboxError.invalid }
                root = parsed
            }
            var servers = root["mcpServers"] as? JSONObject ?? [:]
            if !enabled && servers["foveo"] == nil { return }
            servers["foveo"] = enabled ? entry(agent, token: token) : nil
            root["mcpServers"] = servers
            changed = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) + Data([10])
        }
        if enabled, let root = agent.skillRoot {
            let file = homeURL.appendingPathComponent(root + "/skills/foveo/SKILL.md")
            if !FileManager.default.fileExists(atPath: file.path) {
                try PrivateFile.write(Data(contentsOf: skill), to: file, replace: false)
            }
        }
        guard changed != original else { return }
        guard try PrivateFile.read(url) == original else { throw InboxError.busy }
        try PrivateFile.write(changed, to: url, replace: original != nil)
    }
}

/// Keep unrelated TOML, including comments and whitespace, byte-for-byte. Refuse ambiguous
/// inline server maps and multiline strings instead of guessing where a table ends.
private struct CodexConfig {
    let other: String
    let current: String

    init(_ data: Data) throws {
        guard let text = String(data: data, encoding: .utf8), !text.contains("\"\"\""), !text.contains("'''")
        else { throw InboxError.invalid }
        var retained = "", section = ""
        var inside = false
        var serverMap = false
        let header = #"^\[\s*(?:mcp_servers|"mcp_servers"|'mcp_servers')\s*\.\s*(?:foveo|"foveo"|'foveo')\s*(?:\.[^\]]+)?\]\s*(?:#.*)?$"#
        var remaining = text[...]
        while !remaining.isEmpty {
            let line = remaining.prefix { !$0.isNewline }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let count = line.count + (line.endIndex == remaining.endIndex ? 0 : 1)
            let full = remaining.prefix(count)
            remaining = remaining.dropFirst(count)
            if trimmed.hasPrefix("[") {
                if inside && trimmed.range(of: #"^\[.+\]\s*(?:#.*)?$"#, options: .regularExpression) == nil {
                    throw InboxError.invalid
                }
                serverMap = trimmed.range(of: #"^\[\s*(?:mcp_servers|"mcp_servers"|'mcp_servers')\s*\]"#,
                                          options: .regularExpression) != nil
                inside = trimmed.range(of: header, options: .regularExpression) != nil
            } else if serverMap && trimmed.range(of: #"^["']?foveo["']?\s*[.=]"#, options: .regularExpression) != nil {
                throw InboxError.invalid
            } else if trimmed.range(of: #"^(?:mcp_servers|"mcp_servers"|'mcp_servers')\s*(?:=|\.\s*["']?foveo["']?\s*[.=])"#,
                                    options: .regularExpression) != nil {
                throw InboxError.invalid
            }
            if inside && !trimmed.hasPrefix("#") && !trimmed.isEmpty { section += full }
            else { retained += full }
        }
        other = retained
        current = section
    }

    private func block(_ token: String) throws -> String {
        let quoted = String(decoding: try JSONEncoder().encode(token), as: UTF8.self)
        return """
        [mcp_servers.foveo]
        url = "\(BridgeSettings.defaultURL)/mcp"
        http_headers = { "X-Foveo-Token" = \(quoted) }

        """
    }

    func contains(token: String) throws -> Bool { try current == block(token) }

    func setting(_ token: String?) throws -> Data {
        guard let token else { return Data(other.utf8) }
        let newline = other.isEmpty || other.hasSuffix("\n") ? "" : "\n"
        return try Data((other + newline + block(token)).utf8)
    }
}
