import SwiftUI

struct BatchSummary: Decodable, Identifiable {
    enum Status: String, Decodable { case queued, read, resolved }
    let batchId: String
    let status: Status
    let readBy: String?
    let readAt: String?
    let prompt: String
    let pinCount: Int
    let createdAt: String
    var title: String? = nil
    var id: String { batchId }

    var createdDate: Date? {
        (try? Date(createdAt, strategy: .iso8601)) ??
            (try? Date(createdAt, strategy: .iso8601.time(includingFractionalSeconds: true)))
    }

    var label: String {
        switch status {
        case .queued: "Queued"
        case .read: "Read by " + (readBy.map(AgentConnector.displayName) ?? "AI")
        case .resolved: "Resolved"
        }
    }
}

extension AgentConnector {
    static func displayName(_ client: String) -> String {
        let key = client.lowercased().filter(\.isLetter)
        switch key {
        case "claude", "claudeai", "claudedesktop", "claudeaimcpclient": return "Claude Desktop"
        case "claudecode", "claudecodecli": return "Claude Code"
        case "codex", "codexcli", "codexmcpclient", "codexappserver": return "Codex"
        case "geminicli": return "Gemini"
        case "cursor", "cursoride", "cursormcpclient": return "Cursor"
        default: return Agent.allCases.first { $0.rawValue.lowercased() == key }?.rawValue ?? client
        }
    }
}

@MainActor @Observable
final class InboxActivity {
    var destination = BridgeSettings.defaultURL
    var online = false
    var clients: [String] = []
    var recent: [BatchSummary] = []
    var receiptsUnavailable = false

    func refreshReceipts(_ fetch: () async throws -> [BatchSummary]) async {
        do {
            let batches = try await fetch()
            try Task.checkCancellation()
            recent = batches
            receiptsUnavailable = false
        } catch {
            if !Task.isCancelled { receiptsUnavailable = true }
        }
    }

    func refreshNow(connect: (() throws -> BridgeClient)? = nil) async {
        guard connect != nil || Outside.allows("inbox-activity") else { return }
        do {
            let client: BridgeClient
            if let connect {
                client = try connect()
            } else if destination == BridgeSettings.defaultURL {
                client = try await LocalInbox.shared.ready()
            } else {
                client = try BridgeSettings.client()
            }
            await refreshReceipts { try await client.batches() }
        } catch {
            if !Task.isCancelled { receiptsUnavailable = true }
        }
    }

    func captures(for batch: BatchSummary, in items: [LibraryIndex.Item]) -> [LibraryIndex.Item] {
        let key = Usage.receiptKey(batch.id, destination: destination)
        return items.filter { $0.kind == .still && $0.receiptsByInbox[key.inbox]?.contains(key.batch) == true }
    }

    var openCount: Int { recent.filter { $0.status != .resolved }.count }
    static func displayHost(_ host: String) -> String {
        host.hasSuffix(".ts.net") ? String(host.prefix { $0 != "." }) : host
    }
    var location: String {
        remote ? (URL(string: destination)?.host.map(Self.displayHost) ?? "Remote Machine") : "This Mac"
    }
    var connectionTitle: String { remote && ready ? "Ready · " + location : title }
    var remote: Bool { !BridgeSetup.isLocal(destination) }
    var ready: Bool { online && (remote || !clients.isEmpty) }
    var title: String {
        if remote, let host = URL(string: destination)?.host {
            return (online ? "Connected · " : "Offline · ") + host
        }
        return ready ? "Ready · " + clients.joined(separator: ", ") : "Connect AI…"
    }

    func follow(_ address: String, showBatches: Bool = false) async {
        guard Outside.allows("inbox-activity") else { return }
        if address != destination {
            recent = []
            receiptsUnavailable = false
        }
        destination = address
        clients = []
        online = false
        var current: BridgeClient?
        while !Task.isCancelled {
            do {
                if current == nil {
                    if address == BridgeSettings.defaultURL { current = try await LocalInbox.shared.ready() }
                    else { current = try BridgeSettings.client() }
                }
                guard let client = current else { return }
                let names = try await client.connectedClients()
                try Task.checkCancellation()
                clients = Array(Set(names.map(AgentConnector.displayName))).sorted()
                online = true
                if showBatches {
                    await refreshReceipts { try await client.batches() }
                }
            } catch {
                guard !Task.isCancelled else { return }
                online = false
                receiptsUnavailable = showBatches
                clients = []
                // A denied Keychain read needs a user action, never a repeating prompt.
                if case BridgeError.keychain = error { return }
                current = nil
            }
            try? await Task.sleep(for: .seconds(4))
        }
    }
}

struct ObserveInbox: ViewModifier {
    let activity: InboxActivity
    var showBatches = false
    var enabled = true
    @AppStorage(BridgeSettings.urlKey) private var address = BridgeSettings.defaultURL
    @State private var repair = UUID()

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .bridgePaired)) { _ in repair = UUID() }
            .onReceive(NotificationCenter.default.publisher(for: .foveoBatchSent)) { _ in
                guard enabled && showBatches else { return }
                Task { await activity.refreshNow() }
            }
            .task(id: address + repair.uuidString) { if enabled { await activity.follow(address, showBatches: showBatches) } }
    }
}

struct ConnectionButton: View {
    let activity: InboxActivity
    var compact = false
    var close: () -> Void = {}

    var body: some View {
        Button {
            close()
            SettingsWindowController.showBridge()
        } label: {
            if compact {
                Image(systemName: activity.ready ? "checkmark.circle.fill" : "link.circle")
                    .font(.title3).foregroundStyle(FoveoTheme.secondary)
            } else {
                StatusLabel(title: activity.connectionTitle, color: activity.ready ? FoveoTheme.ready : FoveoTheme.queued)
            }
        }
        .buttonStyle(.plain).help(([activity.title] + (activity.remote ? activity.clients : []) +
                                  ["Connections settings"]).joined(separator: " · "))
        .accessibilityLabel(activity.connectionTitle)
    }
}
