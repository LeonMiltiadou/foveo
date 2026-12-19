import AppKit
import SwiftUI

struct BatchPin: Codable, Identifiable, Equatable, Hashable {
    let id: String
    var number: Int
    var note: String
    var status: String
}

struct BatchSummary: Decodable, Identifiable, Equatable {
    enum Status: String, Decodable { case queued, read, resolved }
    let batchId: String
    var status: Status
    let readBy: String?
    let readAt: String?
    let prompt: String
    let pinCount: Int
    let createdAt: String
    var title: String? = nil
    var source: String? = nil
    var sourceLabel: String? = nil
    var pageUrl: String? = nil
    var note: String? = nil
    var targetName: String? = nil
    var resolvedAt: String? = nil
    var hasThumbnail: Bool? = nil
    var pins: [BatchPin]? = nil
    var id: String { batchId }

    static func parseISO8601(_ value: String?) -> Date? {
        guard let value else { return nil }
        return LocalInboxStore.parseDate(value)
    }

    var createdDate: Date? { Self.parseISO8601(createdAt) }
    var readDate: Date? { Self.parseISO8601(readAt) }
    var resolvedDate: Date? { Self.parseISO8601(resolvedAt) }

    var label: String { status.title }

    /// Who is reading it, when an agent has picked it up.
    var reader: String? { readBy.map(AgentConnector.displayName) }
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
        case "vscode", "visualstudiocode", "code": return "VS Code"
        default: return Agent.allCases.first { $0.rawValue.lowercased() == key }?.rawValue ?? client
        }
    }
}

@MainActor @Observable
final class InboxActivity {
    var destination = BridgeSettings.defaultURL
    var online = false
    let browser = BrowserCheck()
    var clients: [String] = []
    var configuredAgents: [String] = []
    var recent: [BatchSummary] = []
    var receiptsUnavailable = false
    @ObservationIgnored var clientProvider: (() throws -> BridgeClient)?
    @ObservationIgnored private var thumbnailCache: [String: NSImage] = [:]
    @ObservationIgnored private var thumbnailOrder: [String] = []
    @ObservationIgnored private var inFlightThumbnails: [String: Task<NSImage?, Never>] = [:]

    private func normalizedDestination(_ value: String) -> String {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }

    private func thumbnailKey(_ batchId: String) -> String {
        normalizedDestination(destination) + "|" + batchId
    }

    func cachedThumbnail(for batchId: String) -> NSImage? {
        thumbnailCache[thumbnailKey(batchId)]
    }

    func cacheThumbnail(_ image: NSImage, for batchId: String) {
        let key = thumbnailKey(batchId)
        if thumbnailCache[key] == nil {
            thumbnailOrder.append(key)
            if thumbnailOrder.count > 120 {
                let evicted = thumbnailOrder.removeFirst()
                thumbnailCache.removeValue(forKey: evicted)
            }
        }
        thumbnailCache[key] = image
    }

    private func resolveClient(connect: (() throws -> BridgeClient)? = nil) async throws -> BridgeClient {
        if let explicit = connect ?? clientProvider { return try explicit() }
        if normalizedDestination(destination) == BridgeSettings.defaultURL {
            return try await LocalInbox.shared.ready()
        }
        return try BridgeSettings.client()
    }

    /// The Hub this Inbox shows, ready for a request.
    func hubClient(connect: (() throws -> BridgeClient)? = nil) async throws -> BridgeClient {
        try await resolveClient(connect: connect ?? clientProvider)
    }

    func loadThumbnail(for batch: BatchSummary, connect: (() throws -> BridgeClient)? = nil) async -> NSImage? {
        if let hit = cachedThumbnail(for: batch.batchId) { return hit }
        guard batch.hasThumbnail == true else { return nil }
        let provider = connect ?? clientProvider
        guard provider != nil || Outside.allows("inbox-activity") else { return nil }
        let key = thumbnailKey(batch.batchId)
        if let existing = inFlightThumbnails[key] {
            return await existing.value
        }
        let batchId = batch.batchId
        let task = Task<NSImage?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            defer { self.inFlightThumbnails.removeValue(forKey: key) }
            guard let client = try? await self.resolveClient(connect: provider),
                  let data = try? await client.thumbnailData(for: batchId),
                  let image = NSImage(data: data) else { return nil }
            self.cacheThumbnail(image, for: batchId)
            return image
        }
        inFlightThumbnails[key] = task
        return await task.value
    }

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
        let provider = connect ?? clientProvider
        guard provider != nil || Outside.allows("inbox-activity") else { return }
        do {
            let client = try await resolveClient(connect: provider)
            await refreshReceipts { try await client.batches() }
        } catch {
            if !Task.isCancelled { receiptsUnavailable = true }
        }
    }

    func resolveBatch(_ batchId: String, connect: (() throws -> BridgeClient)? = nil) async throws {
        let provider = connect ?? clientProvider
        guard provider != nil || Outside.allows("inbox-activity") else { return }
        let previous = recent
        let now = Date().ISO8601Format()
        if let index = recent.firstIndex(where: { $0.batchId == batchId }) {
            recent[index].status = .resolved
            recent[index].resolvedAt = now
            if var pins = recent[index].pins {
                for i in pins.indices { pins[i].status = "resolved" }
                recent[index].pins = pins
            }
        }
        do {
            let client = try await resolveClient(connect: provider)
            try await client.resolveBatch(batchId)
            await refreshReceipts { try await client.batches() }
        } catch {
            recent = previous
            throw error
        }
    }

    func reopenBatch(_ batchId: String, connect: (() throws -> BridgeClient)? = nil) async throws {
        let provider = connect ?? clientProvider
        guard provider != nil || Outside.allows("inbox-activity") else { return }
        let previous = recent
        if let index = recent.firstIndex(where: { $0.batchId == batchId }) {
            let wasRead = recent[index].readAt?.isEmpty == false
            recent[index].status = wasRead ? .read : .queued
            recent[index].resolvedAt = nil
            if var pins = recent[index].pins {
                for i in pins.indices { pins[i].status = "open" }
                recent[index].pins = pins
            }
        }
        do {
            let client = try await resolveClient(connect: provider)
            try await client.reopenBatch(batchId)
            await refreshReceipts { try await client.batches() }
        } catch {
            recent = previous
            throw error
        }
    }

    func clearResolvedBatches(connect: (() throws -> BridgeClient)? = nil) async throws {
        let provider = connect ?? clientProvider
        guard provider != nil || Outside.allows("inbox-activity") else { return }
        let previous = recent
        recent.removeAll { $0.status == .resolved }
        do {
            let client = try await resolveClient(connect: provider)
            try await client.clearResolvedBatches()
            await refreshReceipts { try await client.batches() }
        } catch {
            recent = previous
            throw error
        }
    }

    func captures(for batch: BatchSummary, in items: [LibraryIndex.Item]) -> [LibraryIndex.Item] {
        let key = Usage.receiptKey(batch.id, destination: destination)
        return items.filter { $0.kind == .still && $0.receiptsByInbox[key.inbox]?.contains(key.batch) == true }
    }

    var openCount: Int { recent.filter { $0.status != .resolved }.count }
    var resolvedCount: Int { recent.filter { $0.status == .resolved }.count }
    static func displayHost(_ host: String) -> String {
        host.hasSuffix(".ts.net") ? String(host.prefix { $0 != "." }) : host
    }
    var location: String {
        remote ? (URL(string: destination)?.host.map(Self.displayHost) ?? "Remote Machine") : "This Mac"
    }
    /// One calm line for the menu bar and sidebar: where pins go, or what to do first.
    var hubStatus: String { ready ? "Hub active · " + location : "Connect an agent" }
    var connectionTitle: String { remote && ready ? "Hub active · " + location : title }
    /// The agents this Hub serves, by name: connected ones first, then the ones set up on this Mac.
    var agentNames: [String] { clients.isEmpty ? configuredAgents : clients }
    /// Where pins go, in a few words for the menu bar footer: "Claude Code & Cursor", "Codex + 2 more", "studio".
    var targetSummary: String {
        if remote { return location }
        let names = agentNames
        switch names.count {
        case 0: return location
        case 1, 2: return names.joined(separator: " & ")
        default: return "\(names[0]) + \(names.count - 1) more"
        }
    }
    /// The shortest target for the sidebar foot, which never truncates: "2 agents", "studio", "This Mac".
    var shortTarget: String {
        if remote { return location }
        let count = agentNames.count
        return count == 0 ? location : "\(count) agent\(count == 1 ? "" : "s")"
    }
    var remote: Bool { !BridgeSetup.isLocal(destination) }
    var ready: Bool { online && (remote || !clients.isEmpty || !configuredAgents.isEmpty) }
    var title: String {
        if remote, let host = URL(string: destination)?.host {
            return (online ? "Hub active · " : "Hub offline · ") + host
        }
        if !online { return "Connect an agent" }
        if !clients.isEmpty { return "Hub active · " + clients.joined(separator: ", ") }
        if !configuredAgents.isEmpty { return "Hub active · " + configuredAgents.joined(separator: ", ") }
        return "Connect an agent"
    }

    func follow(_ address: String, showBatches: Bool = false) async {
        guard Outside.allows("inbox-activity") else { return }
        if address != destination {
            recent = []
            receiptsUnavailable = false
        }
        browser.reset()
        destination = address
        clients = []
        configuredAgents = []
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
                if !remote {
                    let token = client.token
                    configuredAgents = await Task.detached(priority: .utility) {
                        AgentConnector().configuredAgents(token: token).map(\.rawValue)
                    }.value
                } else {
                    configuredAgents = []
                }
                try Task.checkCancellation()
                online = true
                if showBatches {
                    await refreshReceipts { try await client.batches() }
                    try Task.checkCancellation()
                    await browser.refresh(hub: address, record: UserDefaults.standard.string(forKey: BrowserLink.key), client: client)
                }
            } catch {
                guard !Task.isCancelled else { return }
                browser.reset()
                online = false
                receiptsUnavailable = showBatches
                clients = []
                configuredAgents = []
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
            FoveoStudioWindow.showSettings(.connections)
        } label: {
            if compact {
                Image(systemName: activity.ready ? "checkmark.circle.fill" : "link.circle")
                    .font(.title3).foregroundStyle(FoveoTheme.secondary)
            } else {
                StatusLabel(title: activity.connectionTitle, color: activity.ready ? FoveoTheme.accent : FoveoTheme.queued)
            }
        }
        .buttonStyle(.plain).help(([activity.title] + (activity.remote ? activity.clients : []) +
                                  ["Connections settings"]).joined(separator: " · "))
        .accessibilityLabel(activity.connectionTitle)
    }
}
