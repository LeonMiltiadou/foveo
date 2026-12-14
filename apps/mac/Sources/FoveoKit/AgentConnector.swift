import Foundation

enum AgentConfigError: LocalizedError, Equatable {
    case symlink(agent: String, path: String)
    case unwritable(agent: String, path: String)
    case invalidFormat(agent: String, path: String)

    var errorDescription: String? {
        switch self {
        case let .symlink(agent, path):
            "\(agent)’s config (\(path)) is a symlink, so Foveo won’t overwrite it. Copy the config snippet and add it manually."
        case let .unwritable(agent, path):
            "Couldn’t write to \(agent)’s config (\(path)). Check file permissions or copy the config snippet."
        case let .invalidFormat(agent, path):
            "Couldn’t parse \(agent)’s config (\(path)). Copy the config snippet and add it manually."
        }
    }
}

struct AgentConnector {
    enum Agent: String, CaseIterable, Identifiable {
        case claude = "Claude Code", codex = "Codex", cursor = "Cursor", vscode = "VS Code", gemini = "Gemini"
        case antigravity = "Antigravity", windsurf = "Windsurf", desktop = "Claude Desktop", pi = "Pi"
        var id: Self { self }

        var config: String {
            switch self {
            case .claude: ".claude.json"
            case .codex: ".codex/config.toml"
            case .cursor: ".cursor/mcp.json"
            case .vscode: "Library/Application Support/Code/User/mcp.json"
            case .gemini: ".gemini/settings.json"
            case .antigravity: ".gemini/antigravity/mcp_config.json"
            case .windsurf: ".codeium/windsurf/mcp_config.json"
            case .desktop: "Library/Application Support/Claude/claude_desktop_config.json"
            case .pi: ".pi/agent/mcp.json"
            }
        }

        var serversKey: String {
            self == .vscode ? "servers" : "mcpServers"
        }

        var skillRoot: String? {
            switch self {
            case .claude: ".claude"
            case .codex: ".codex"
            case .cursor: ".cursor"
            case .vscode: nil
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
            case .vscode: ["Library/Application Support/Code", "/Applications/Visual Studio Code.app"]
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

    func configuredAgents(token: String) -> [Agent] {
        Agent.allCases.filter { configured($0, token: token) }
    }

    private func entry(_ agent: Agent, token: String) -> JSONObject {
        let url = BridgeSettings.defaultURL + "/mcp"
        let headers = ["X-Foveo-Token": token]
        switch agent {
        case .claude, .pi, .vscode: return ["type": "http", "url": url, "headers": headers]
        case .gemini: return ["httpUrl": url, "headers": headers]
        case .windsurf, .antigravity: return ["serverUrl": url, "headers": headers]
        case .desktop:
            // Claude Desktop launches local servers over stdio. Relay to the same authenticated inbox.
            return ["command": executable.path]
        case .cursor, .codex: return ["url": url, "headers": headers]
        }
    }

    func configSnippet(for agent: Agent, token: String) -> String {
        if agent == .codex {
            let quoted = (try? String(decoding: JSONEncoder().encode(token), as: UTF8.self)) ?? "\"\(token)\""
            return """
            [mcp_servers.foveo]
            url = "\(BridgeSettings.defaultURL)/mcp"
            http_headers = { "X-Foveo-Token" = \(quoted) }
            """
        }
        let payload: JSONObject = [agent.serversKey: ["foveo": entry(agent, token: token)]]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return ""
    }

    private func displayPath(for agent: Agent) -> String {
        "~/" + agent.config
    }

    static func stripJSONC(_ text: String) -> String {
        // First pass: remove // and /* */ comments outside double-quoted strings.
        var noComments = ""
        noComments.reserveCapacity(text.count)
        let chars = Array(text)
        var i = 0
        var inString = false
        while i < chars.count {
            let c = chars[i]
            if inString {
                noComments.append(c)
                if c == "\\" && i + 1 < chars.count {
                    noComments.append(chars[i + 1])
                    i += 2
                    continue
                }
                if c == "\"" { inString = false }
                i += 1
            } else {
                if c == "\"" {
                    inString = true
                    noComments.append(c)
                    i += 1
                } else if c == "/" && i + 1 < chars.count && chars[i + 1] == "/" {
                    i += 2
                    while i < chars.count && chars[i] != "\n" && chars[i] != "\r" { i += 1 }
                } else if c == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                    i += 2
                    while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                    if i + 1 < chars.count { i += 2 } else { i = chars.count }
                } else {
                    noComments.append(c)
                    i += 1
                }
            }
        }
        // Second pass: remove trailing commas before } or ] outside strings.
        var cleaned = ""
        cleaned.reserveCapacity(noComments.count)
        let stripped = Array(noComments)
        i = 0
        inString = false
        while i < stripped.count {
            let c = stripped[i]
            if inString {
                cleaned.append(c)
                if c == "\\" && i + 1 < stripped.count {
                    cleaned.append(stripped[i + 1])
                    i += 2
                    continue
                }
                if c == "\"" { inString = false }
                i += 1
            } else if c == "\"" {
                inString = true
                cleaned.append(c)
                i += 1
            } else if c == "," {
                var j = i + 1
                while j < stripped.count && (stripped[j] == " " || stripped[j] == "\t" || stripped[j] == "\n" || stripped[j] == "\r") {
                    j += 1
                }
                if j < stripped.count && (stripped[j] == "}" || stripped[j] == "]") {
                    i += 1
                } else {
                    cleaned.append(c)
                    i += 1
                }
            } else {
                cleaned.append(c)
                i += 1
            }
        }
        return cleaned
    }

    private static func parseJSONObject(_ data: Data) throws -> JSONObject {
        if let direct = try? JSONSerialization.jsonObject(with: data) as? JSONObject {
            return direct
        }
        guard let text = String(data: data, encoding: .utf8) else { throw InboxError.invalid }
        let cleaned = Data(stripJSONC(text).utf8)
        guard let parsed = try JSONSerialization.jsonObject(with: cleaned) as? JSONObject else {
            throw InboxError.invalid
        }
        return parsed
    }

    func configured(_ agent: Agent, token: String) -> Bool {
        guard let existing = try? PrivateFile.read(homeURL.appendingPathComponent(agent.config)) else { return false }
        if agent == .codex {
            return (try? CodexConfig(existing).contains(token: token)) == true
        }
        guard let root = try? Self.parseJSONObject(existing),
              let servers = root[agent.serversKey] as? JSONObject,
              let current = servers["foveo"] as? NSDictionary else { return false }
        return current.isEqual(to: entry(agent, token: token))
    }

    func set(_ agent: Agent, enabled: Bool, token: String) throws {
        let url = homeURL.appendingPathComponent(agent.config)
        let labelPath = displayPath(for: agent)
        let original = try PrivateFile.read(url)
        guard enabled || original != nil else { return }
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw AgentConfigError.symlink(agent: agent.rawValue, path: labelPath)
        }
        guard !enabled || (token.count >= 16 && token.rangeOfCharacter(from: .controlCharacters) == nil)
        else { throw InboxError.invalid }
        let changed: Data
        if agent == .codex {
            do {
                changed = try CodexConfig(original ?? Data()).setting(enabled ? token : nil)
            } catch {
                throw AgentConfigError.invalidFormat(agent: agent.rawValue, path: labelPath)
            }
        } else {
            var root = JSONObject()
            if let original, !original.isEmpty {
                do {
                    let parsed = try Self.parseJSONObject(original)
                    guard parsed[agent.serversKey] == nil || parsed[agent.serversKey] is JSONObject else {
                        throw AgentConfigError.invalidFormat(agent: agent.rawValue, path: labelPath)
                    }
                    root = parsed
                } catch let error as AgentConfigError {
                    throw error
                } catch {
                    throw AgentConfigError.invalidFormat(agent: agent.rawValue, path: labelPath)
                }
            }
            var servers = root[agent.serversKey] as? JSONObject ?? [:]
            if !enabled && servers["foveo"] == nil { return }
            servers["foveo"] = enabled ? entry(agent, token: token) : nil
            root[agent.serversKey] = servers
            changed = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) + Data([10])
        }
        if enabled, let root = agent.skillRoot {
            let file = homeURL.appendingPathComponent(root + "/skills/foveo/SKILL.md")
            if !FileManager.default.fileExists(atPath: file.path) {
                try? PrivateFile.write(Data(contentsOf: skill), to: file, replace: false)
            }
        }
        guard changed != original else { return }
        guard try PrivateFile.read(url) == original else { throw InboxError.busy }
        do {
            try PrivateFile.write(changed, to: url, replace: original != nil)
        } catch {
            throw AgentConfigError.unwritable(agent: agent.rawValue, path: labelPath)
        }
    }
}

/// Keep unrelated TOML, including comments, whitespace, and multiline strings, byte-for-byte.
/// Refuse ambiguous inline server maps instead of guessing where a table ends.
private struct CodexConfig {
    let other: String
    let current: String

    init(_ data: Data) throws {
        guard let text = String(data: data, encoding: .utf8) else { throw InboxError.invalid }
        var retained = "", section = ""
        var inside = false
        var serverMap = false
        var multilineDelimiter: String? = nil
        let header = #"^\[\s*(?:mcp_servers|"mcp_servers"|'mcp_servers')\s*\.\s*(?:foveo|"foveo"|'foveo')\s*(?:\.[^\]]+)?\]\s*(?:#.*)?$"#
        var remaining = text[...]
        while !remaining.isEmpty {
            let line = remaining.prefix { !$0.isNewline }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let count = line.count + (line.endIndex == remaining.endIndex ? 0 : 1)
            let full = remaining.prefix(count)
            remaining = remaining.dropFirst(count)

            if let delimiter = multilineDelimiter {
                if inside { section += full } else { retained += full }
                multilineDelimiter = Self.advanceMultiline(line, current: delimiter)
                continue
            }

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
            multilineDelimiter = Self.advanceMultiline(line, current: nil)
        }
        guard multilineDelimiter == nil else { throw InboxError.invalid }
        other = retained
        current = section
    }

    private static func advanceMultiline(_ line: Substring, current: String?) -> String? {
        let chars = Array(line)
        var i = 0
        var active = current
        while i < chars.count {
            if let delimiter = active {
                let quote: Character = delimiter == "\"\"\"" ? "\"" : "'"
                if quote == "\"", chars[i] == "\\" {
                    i += 2
                    continue
                }
                if i + 2 < chars.count && chars[i] == quote && chars[i + 1] == quote && chars[i + 2] == quote {
                    active = nil
                    i += 3
                    continue
                }
                i += 1
            } else {
                let c = chars[i]
                if c == "#" { break }
                if c == "\"" {
                    if i + 2 < chars.count && chars[i + 1] == "\"" && chars[i + 2] == "\"" {
                        active = "\"\"\""
                        i += 3
                    } else {
                        i += 1
                        while i < chars.count {
                            if chars[i] == "\\" { i += 2; continue }
                            if chars[i] == "\"" { i += 1; break }
                            i += 1
                        }
                    }
                } else if c == "'" {
                    if i + 2 < chars.count && chars[i + 1] == "'" && chars[i + 2] == "'" {
                        active = "'''"
                        i += 3
                    } else {
                        i += 1
                        while i < chars.count {
                            if chars[i] == "'" { i += 1; break }
                            i += 1
                        }
                    }
                } else {
                    i += 1
                }
            }
        }
        return active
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
