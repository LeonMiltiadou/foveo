import SwiftUI

@MainActor @Observable
final class BridgeSetup {
    static let command = """
    npm ci
    npm run build:mcp
    node packages/mcp/dist/cli.js init --local --no-pair
    """

    static func detectedAgents(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                               exists: (String) -> Bool = FileManager.default.fileExists(atPath:)) -> [String] {
        let agents: [(String, [String], String?)] = [
            ("Claude Code", [".claude", ".claude.json"], "claude"),
            ("Codex", [".codex", "/Applications/Codex.app"], "codex"),
            ("Cursor", [".cursor", "/Applications/Cursor.app"], nil),
            ("Gemini", [".gemini"], "gemini"),
            ("Windsurf", [".codeium/windsurf", "/Applications/Windsurf.app"], nil),
            ("Claude Desktop", ["Library/Application Support/Claude", "/Applications/Claude.app"], nil),
            ("Pi", [".pi"], "pi")
        ]
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":")
            + ["/opt/homebrew/bin", "/usr/local/bin", home.appendingPathComponent(".local/bin").path]
        return agents.compactMap { name, markers, command in
            if markers.contains(where: { exists($0.hasPrefix("/") ? $0 : home.appendingPathComponent($0).path) }) {
                return name
            }
            guard let command, paths.contains(where: { exists($0 + "/" + command) }) else { return nil }
            return name
        }
    }

    var remote: Bool
    var address: String
    var token = ""
    var agents: [String] = []
    var checking = false
    var needsSetup = true
    var connected = false
    var status: String?
    private(set) var saved: String

    init(saved: String = BridgeSettings.address) {
        self.saved = saved
        let remote = !Self.isLocal(saved)
        self.remote = remote
        address = remote ? saved : ""
    }

    func load(_ address: String) {
        saved = address
        remote = !usingLocal
        self.address = remote ? address : ""
        token = ""
        status = nil
        connected = false
    }

    static func isLocal(_ address: String) -> Bool {
        guard let url = try? BridgeClient.endpoint(address) else { return false }
        return BridgeClient.local(url)
    }

    var usingLocal: Bool { Self.isLocal(saved) }

    func endpoint() throws -> URL {
        if !remote { return try BridgeClient.endpoint(usingLocal ? saved : BridgeSettings.defaultURL) }
        guard let url = try? BridgeClient.endpoint(address), url.scheme == "https", !BridgeClient.local(url)
        else { throw BridgeError.remoteAddress }
        return url
    }

    func refresh() async {
        guard !Outside.isInert, !checking else { return }
        connected = false
        status = nil
        if remote {
            guard !usingLocal, address == saved, token.isEmpty else { return }
        } else {
            agents = Self.detectedAgents()
        }
        await check(save: false)
    }

    func check(save: Bool) async {
        guard !Outside.isInert, !checking else { return }
        checking = true
        defer { checking = false }
        connected = false
        status = nil
        do {
            let url = try endpoint()
            let entered = token.trimmingCharacters(in: .whitespacesAndNewlines)
            let manual = remote && !entered.isEmpty ? entered : try BridgeSettings.manualToken(for: url)
            let client = try BridgeClient(url: url, manualToken: manual)
            needsSetup = false
            let previous = saved
            let count = try await client.connectedTargets().count
            try Task.checkCancellation()
            guard saved == previous else { return }
            if save {
                if remote && !entered.isEmpty {
                    try BridgeSettings.save(url: url, token: entered)
                } else {
                    UserDefaults.standard.set(url.absoluteString, forKey: BridgeSettings.urlKey)
                }
                saved = url.absoluteString
                token = ""
            }
            connected = true
            status = count == 0 ? "Connected" : "Connected · \(count) destination\(count == 1 ? "" : "s")"
        } catch BridgeError.notPaired(let local) {
            needsSetup = true
            status = local ? "Not connected yet" : "Enter the access token from your remote machine."
        } catch BridgeError.unauthorized where !remote {
            needsSetup = true
            status = "Your AI app rejected the connection. Run setup again."
        } catch BridgeError.unreachable where !remote {
            status = "Open or restart your AI app, then check again."
        } catch {
            if !Task.isCancelled { status = error.localizedDescription }
        }
    }
}
