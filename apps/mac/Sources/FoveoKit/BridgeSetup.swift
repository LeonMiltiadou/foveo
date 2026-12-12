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
    private(set) var rejectedLocalURL: URL?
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
        rejectedLocalURL = nil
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
        await check(.refresh)
    }

    enum Action { case refresh, save, useAutomatic }

    func check(_ action: Action) async {
        guard !Outside.isInert else { return }
        await check(action, read: BridgeSettings.manualToken, connect: { url, token in
            try await BridgeClient(url: url, manualToken: token).connectedTargets().count
        }, persist: { url, token in
            if let token { try BridgeSettings.save(url: url, token: token) }
            else { UserDefaults.standard.set(url.absoluteString, forKey: BridgeSettings.urlKey) }
        })
    }

    func check(_ action: Action, read: (URL) throws -> String,
               connect: (URL, String) async throws -> Int, persist: (URL, String?) throws -> Void) async {
        guard !checking else { return }
        let previous = saved
        var localOverride: URL?
        checking = true
        defer { checking = false }
        do {
            let url = try endpoint()
            let entered = token.trimmingCharacters(in: .whitespacesAndNewlines)
            let manual: String
            if action == .useAutomatic {
                guard !remote, rejectedLocalURL == url else { return }
                manual = ""
            } else {
                rejectedLocalURL = nil
                manual = remote && !entered.isEmpty ? entered : try read(url)
                if !remote && !manual.isEmpty { localOverride = url }
            }
            let count = try await connect(url, manual)
            try Task.checkCancellation()
            guard saved == previous else { return }
            if action != .refresh {
                // An empty value clears only the rejected override. Nil keeps existing credentials.
                let replacement = action == .useAutomatic ? "" : (remote && !entered.isEmpty ? entered : nil)
                try persist(url, replacement)
                saved = url.absoluteString
                token = ""
            }
            rejectedLocalURL = nil
            connected = true
            status = count == 0 ? "Connected" : "Connected · \(count) destination\(count == 1 ? "" : "s")"
        } catch {
            guard saved == previous, !Task.isCancelled else { return }
            connected = false
            switch error as? BridgeError {
            case .notPaired(let local):
                status = local ? "Not connected yet" : "Enter the access token from your remote machine."
            case .unauthorized where !remote:
                rejectedLocalURL = localOverride
                status = localOverride == nil ? "Your AI app rejected the connection. Run setup again."
                    : "Your AI app rejected the saved connection."
            case .unreachable where !remote:
                status = "Open or restart your AI app, then check again."
            default:
                status = error.localizedDescription
            }
        }
    }
}
