import Foundation

// Agents on this Mac and Hands. Kept beside AgentConnector, outside Hands/, because copying the test
// prompt is the person's own clipboard action, and Hands code never touches the clipboard.

/// Where one AI agent on this Mac stands with Hands, from its MCP config and the hub's live handshakes.
enum HandsAgentState: Equatable {
    /// Connected, and its latest tool list holds the Hands tools.
    case liveWithHands
    /// Connected, but it listed its tools while Hands was off: it needs a reload or a new chat.
    case needsReload
    /// Foveo is in its MCP config (or it is connected while Hands is off).
    case configured
    /// Foveo is not in its MCP config yet.
    case notConnected
}

struct HandsAgentRow: Identifiable, Equatable {
    let name: String
    let state: HandsAgentState
    /// It has made a real MCP handshake with this Mac's hub.
    var live = false
    /// Foveo knows where its config lives, so Connect can add itself there.
    var connectable = true
    var id: String { name }

    /// One row per agent that is installed, configured or connected. Known agents come first, in Foveo's
    /// usual order. An agent's most recent session speaks for it, so a long-closed window never pins it amber.
    static func rows(detected: [String], configured: Set<String>, sessions: [MCPClientSession], handsOn: Bool) -> [HandsAgentRow] {
        var latest = [String: MCPClientSession]()
        for session in sessions where (latest[session.agent]?.lastSeen ?? .distantPast) < session.lastSeen {
            latest[session.agent] = session
        }
        let known = AgentConnector.Agent.allCases.map(\.rawValue)
        let wanted = Set(detected).union(configured).union(latest.keys)
        let names = known.filter(wanted.contains) + wanted.subtracting(known).sorted()
        return names.map { name in
            let session = latest[name]
            let state: HandsAgentState
            switch (session?.handsVisible, handsOn) {
            case (true?, true): state = .liveWithHands
            case (false?, true): state = .needsReload
            default: state = session != nil || configured.contains(name) ? .configured : .notConnected
            }
            return HandsAgentRow(name: name, state: state, live: session != nil, connectable: known.contains(name))
        }
    }
}

/// The first thing to paste into a newly connected agent, to watch Hands answer.
enum AgentTestPrompt {
    static let text = "Use Foveo Hands to list my open windows."

    @MainActor static func copy() { Clipboard.write(string: text) }
}
