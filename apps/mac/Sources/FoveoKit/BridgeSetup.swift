import SwiftUI

@MainActor @Observable
final class BridgeSetup {
    static func detectedAgents(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                               exists: (String) -> Bool = FileManager.default.fileExists(atPath:)) -> [String] {
        AgentConnector(homeURL: home).detected(exists: exists).map(\.rawValue)
    }

    private let connector = AgentConnector()
    var client: BridgeClient?
    /// The Hub Chrome was last paired with from this Mac.
    var chromePairedHub: String? = ChromePairing.hub()
    var enabled = Set<String>()
    var activeAgents = Set<String>()
    private var connectionGeneration = UUID()
    private var handshakeUnavailable = false
    let discovery = PeerDiscovery()

    private var manualChoice: Bool?
    private(set) var connecting: String?
    private(set) var manualHint: String?

    var manualExpanded: Bool {
        get { manualChoice ?? (remote && discovery.machines.isEmpty && !discovery.searching && !connected && !checking) }
        set { manualChoice = newValue }
    }

    var activeRemoteHost: String? {
        guard !usingLocal else { return nil }
        return URL(string: saved)?.host
    }

    var connectedHost: String? {
        guard remote, connected, !usingLocal else { return nil }
        return URL(string: saved)?.host
    }

    func editAddress(_ value: String) {
        address = value
        token = ""
        code = ""
        status = nil
        manualHint = nil
        manualExpanded = true
    }

    private func offerManual(_ machine: NearbyMachine) {
        editAddress(machine.address.absoluteString)
        useToken = false
        manualHint = machine.network == "Tailscale"
            ? "This machine isn’t set up to connect automatically over Tailscale yet. Enter a 6-character code or open a pairing link."
            : "Enter a 6-character code or open a pairing link from this machine."
    }

    func connect(_ machine: NearbyMachine) async {
        guard !Outside.isInert else { return }
        await connect(machine, pair: BridgeClient.pairViaTailscale) { url, token in
            guard BridgeSettings.address == saved else { throw CancellationError() }
            try BridgeSettings.save(url: url, token: token)
            LocalInbox.shared.stop()
        }
    }

    func connect(_ machine: NearbyMachine, pair: (URL, String) async throws -> BridgeClient,
                 save: (URL, String) throws -> Void) async {
        guard !checking, machine.address.scheme == "https", !BridgeClient.local(machine.address) else { return }
        guard machine.canConnectDirectly else { offerManual(machine); return }
        let generation = connectionGeneration
        checking = true
        connecting = machine.id
        status = nil
        defer { connecting = nil; checking = false }
        do {
            let paired = try await pair(machine.address, Host.current().localizedName ?? "Mac")
            try await paired.checkHealth()
            guard !Task.isCancelled, generation == connectionGeneration else { return }
            try save(machine.address, paired.token)
            load(machine.address.absoluteString)
            connected = true
        } catch {
            guard !Task.isCancelled, generation == connectionGeneration, !(error is CancellationError) else { return }
            if error is BridgeClient.TailscalePairError { offerManual(machine) }
            else if error as? BridgeError == .keychain { status = BridgeError.keychain.localizedDescription }
            else { status = "Couldn’t reach \(machine.name). Check the connection and try again." }
        }
    }

    func switchToMac() async {
        guard !checking else { return }
        remote = false
        await check(.save)
    }

    func connectManual() async {
        guard !Outside.isInert, !checking else { return }
        let previous = saved
        checking = true
        status = nil
        defer { checking = false }
        do {
            let url = try BridgeClient.endpoint(address)
            guard url.scheme == "https", !BridgeClient.local(url) else { throw BridgeError.remoteAddress }
            if useToken {
                let entered = token.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !entered.isEmpty else { throw BridgeError.notPaired(local: false) }
                let remoteClient = try BridgeClient(url: url, manualToken: entered)
                try await remoteClient.checkHealth()
                try Task.checkCancellation()
                guard saved == previous else { return }
                try BridgeSettings.save(url: url, token: entered)
                load(url.absoluteString)
                LocalInbox.shared.stop()
                client = remoteClient
                showConnection(0)
            } else {
                let link = try PairLink(url: url, code: code)
                let count = try await link.connect { targetURL, value in
                    guard previous == saved else { throw CancellationError() }
                    try BridgeSettings.save(url: targetURL, token: value)
                }
                load(link.url.absoluteString)
                if !usingLocal { LocalInbox.shared.stop() }
                showConnection(count)
            }
        } catch {
            guard saved == previous, !Task.isCancelled else { return }
            status = error.localizedDescription
        }
    }

    func followHandshakes() async {
        guard !Outside.isInert else { return }
        while !Task.isCancelled && !remote {
            if let client, connected {
                await pollHandshakes { try await client.connectedClients() }
            }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    func pollHandshakes(_ fetch: () async throws -> [String]) async {
        let generation = connectionGeneration
        let names = try? await fetch()
        guard !Task.isCancelled, generation == connectionGeneration, connected, !remote else { return }
        handshakeUnavailable = names == nil
        if let names { activeAgents = Set(names.map(AgentConnector.displayName)) }
    }

    func agentStatus(_ name: String) -> String? {
        guard enabled.contains(name) else { return nil }
        guard connected, !handshakeUnavailable else { return "Status unavailable" }
        return activeAgents.contains(name) ? "Connected" : "Restart \(name) once to finish"
    }

    var code = ""
    var useToken = false
    var notice: String?
    var failedConfigSnippet: (agent: String, snippet: String)?
    var snippetCopied = false

    func copyFailedConfigSnippet() {
        guard let snippet = failedConfigSnippet?.snippet, !snippet.isEmpty else { return }
        Clipboard.write(string: snippet)
        snippetCopied = true
    }

    func toggle(_ name: String, on: Bool) {
        guard Outside.allows("configure-agent"), let agent = AgentConnector.Agent(rawValue: name),
              let client, connected else { return }
        failedConfigSnippet = nil
        snippetCopied = false
        do {
            try connector.set(agent, enabled: on, token: client.token)
            if on { enabled.insert(name) } else { enabled.remove(name) }
            notice = on ? nil : "Restart \(name) to apply the change."
        } catch let error as AgentConfigError {
            notice = error.localizedDescription
            if on {
                failedConfigSnippet = (name, connector.configSnippet(for: agent, token: client.token))
            }
        } catch {
            notice = "Couldn’t update \(name). Check its settings file and try again."
            if on {
                failedConfigSnippet = (name, connector.configSnippet(for: agent, token: client.token))
            }
        }
    }

    func pairBrowser() async {
        guard Outside.allows("pair-browser"), connected else { return }
        await pairBrowser(open: BrowserOpener.openPreferringChrome)
    }

    /// Pairs Chrome with the Hub this Mac is using right now, so Mac and Chrome never drift to
    /// different Hubs. The link is minted by that Hub and opened in Chrome when it's installed.
    func pairBrowser(open: (URL) -> Bool, defaults: UserDefaults = .standard) async {
        guard connected else { return }
        failedConfigSnippet = nil
        snippetCopied = false
        do {
            let active = try client ?? BridgeSettings.client()
            let link = try await active.browserPairURL()
            guard open(link) else { throw BridgeError.unreachable }
            ChromePairing.record(hub: saved, defaults: defaults)
            chromePairedHub = ChromePairing.hub(defaults: defaults)
            notice = "Finish in the Chrome tab that just opened. The link works for five minutes."
        } catch { notice = "Couldn’t open Chrome. Check your Hub connection and try again." }
    }

    /// Whether Chrome was last paired with the Hub this Mac uses.
    var chromeSync: ChromePairing.Sync { ChromePairing.sync(current: saved, pairedTo: chromePairedHub) }

    func copyPairLink() async {
        guard Outside.allows("pair-browser"), connected else { return }
        failedConfigSnippet = nil
        snippetCopied = false
        do {
            let active = try client ?? BridgeSettings.client()
            let link = try await active.browserPairURL()
            Clipboard.write(string: link.absoluteString)
            ChromePairing.record(hub: saved)
            chromePairedHub = ChromePairing.hub()
            notice = "Pairing link copied. Paste it into Chrome within five minutes."
        } catch {
            notice = "Couldn’t create a pairing link. Check your Hub connection and try again."
        }
    }

    var remote: Bool {
        didSet {
            guard oldValue != remote else { return }
            manualChoice = nil
            manualHint = nil
            useToken = false
            if remote { address = usingLocal ? "" : saved }
            connected = false
            status = nil
            code = ""
            token = ""
            notice = nil
            failedConfigSnippet = nil
            snippetCopied = false
        }
    }

    private func showConnection(_ count: Int) {
        connected = true
        if remote {
            status = nil
            return
        }
        status = "Connected · \(count) live target\(count == 1 ? "" : "s")"
    }

    var address: String
    var token = ""
    var agents: [String] = []
    private var pendingRefresh: ((BridgeSetup) -> Void)?
    var checking = false {
        didSet {
            guard !checking, let refresh = pendingRefresh else { return }
            pendingRefresh = nil
            refresh(self)
        }
    }
    private(set) var rejectedLocalURL: URL?
    var connected = false {
        didSet {
            if !connected {
                connectionGeneration = UUID()
                activeAgents = []
                handshakeUnavailable = false
                client = nil
            }
        }
    }
    var status: String?
    private(set) var saved: String

    init(saved: String = BridgeSettings.address) {
        self.saved = saved
        let remote = !Self.isLocal(saved)
        self.remote = remote
        address = remote ? saved : ""
    }

    // Invalidate an older attempt immediately, then check the latest destination once idle.
    func destinationChanged(_ address: String, refresh: @escaping (BridgeSetup) -> Void = { setup in
        Task { await setup.refresh() }
    }) {
        load(address)
        if checking { pendingRefresh = refresh }
        else { refresh(self) }
    }

    func load(_ address: String) {
        manualChoice = nil
        manualHint = nil
        rejectedLocalURL = nil
        saved = address
        remote = !usingLocal
        self.address = remote ? address : ""
        code = ""
        useToken = false
        notice = nil
        failedConfigSnippet = nil
        snippetCopied = false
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
        if remote {
            guard !usingLocal, address == saved, token.isEmpty, code.isEmpty else { return }
        }
        notice = nil
        failedConfigSnippet = nil
        snippetCopied = false
        connected = false
        status = nil
        await check(.refresh)
    }

    enum Action { case refresh, save, useAutomatic }

    func check(_ action: Action) async {
        guard !Outside.isInert else { return }
        if !remote && (!usingLocal || saved == BridgeSettings.defaultURL) {
            guard !checking else { return }
            checking = true
            defer { checking = false }
            do {
                let previous = saved
                agents = connector.detected().map(\.rawValue)
                let ready = try await LocalInbox.shared.ready()
                guard !Task.isCancelled, !remote, previous == saved else { return }
                client = ready
                enabled = Set(agents.filter { name in
                    guard let agent = AgentConnector.Agent(rawValue: name) else { return false }
                    return connector.configured(agent, token: ready.token)
                })
                if action == .save {
                    saved = BridgeSettings.defaultURL
                    UserDefaults.standard.set(saved, forKey: BridgeSettings.urlKey)
                }
                connected = true
                status = "Ready on this Mac"
            } catch {
                connected = false
                status = "Couldn’t start the inbox on port 47832. Check for another app using port 47832."
            }
            return
        }
        if remote && !useToken && action == .save {
            guard !checking else { return }
            checking = true
            defer { checking = false }
            do {
                let link = try PairLink(url: BridgeClient.endpoint(address), code: code)
                let previous = saved
                let count = try await link.connect { url, value in
                    guard previous == saved else { throw CancellationError() }
                    try BridgeSettings.save(url: url, token: value)
                }
                load(link.url.absoluteString)
                if !usingLocal { LocalInbox.shared.stop() }
                showConnection(count)
            } catch {
                status = error.localizedDescription
            }
            return
        }
        await check(action, read: BridgeSettings.manualToken, connect: { url, token in
            let client = try BridgeClient(url: url, manualToken: token)
            if remote {
                try await client.checkHealth()
                return 0
            }
            return try await client.connectedTargets().count
        }, persist: { url, token in
            if let token { try BridgeSettings.save(url: url, token: token) }
            else { UserDefaults.standard.set(url.absoluteString, forKey: BridgeSettings.urlKey) }
            if !BridgeClient.local(url) { LocalInbox.shared.stop() }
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
                if remote {
                    address = saved
                    manualChoice = nil
                    manualHint = nil
                    useToken = false
                }
                token = ""
            }
            rejectedLocalURL = nil
            showConnection(count)
        } catch {
            guard saved == previous, !Task.isCancelled else { return }
            if !remote || action == .refresh { connected = false }
            switch error as? BridgeError {
            case .notPaired(let local):
                status = local ? "Not connected yet" : "Enter the code from your remote machine."
            case .unauthorized where !remote:
                rejectedLocalURL = localOverride
                status = localOverride == nil ? "Your agent app rejected the connection. Run setup again."
                    : "Your agent app rejected the saved connection."
            case .unreachable where !remote:
                status = "Open or restart your agent app, then check again."
            default:
                status = error.localizedDescription
            }
        }
    }
}

extension Notification.Name {
    static let bridgePaired = Notification.Name("FoveoBridgePaired")
}

/// Remembers which Hub Chrome was paired with from this Mac, so Settings can say whether Mac and
/// Chrome send to the same place.
@MainActor
enum ChromePairing {
    static let key = "chrome.pairedHub"

    enum Sync: Equatable {
        case notPaired
        case sameHub
        case otherHub(String)
    }

    static func hub(defaults: UserDefaults = .standard) -> String? { defaults.string(forKey: key) }

    static func record(hub: String, defaults: UserDefaults = .standard) {
        defaults.set(TargetMemory.hubKey(hub), forKey: key)
    }

    static func sync(current: String, pairedTo: String?) -> Sync {
        guard let pairedTo, !pairedTo.isEmpty else { return .notPaired }
        if TargetMemory.hubKey(current) == TargetMemory.hubKey(pairedTo) { return .sameHub }
        let host = BridgeSetup.isLocal(pairedTo) ? "This Mac" : (URL(string: pairedTo)?.host.map(InboxActivity.displayHost) ?? pairedTo)
        return .otherHub(host)
    }
}

/// Opens pairing links in Google Chrome when it's installed, so the extension that gets paired is
/// the one in Chrome, not whatever the default browser happens to be.
@MainActor
enum BrowserOpener {
    static let chromeBundleIDs = ["com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev",
                                  "com.google.Chrome.canary"]

    static func openPreferringChrome(_ url: URL) -> Bool {
        let workspace = NSWorkspace.shared
        guard let chrome = chromeBundleIDs.lazy.compactMap({ workspace.urlForApplication(withBundleIdentifier: $0) }).first else {
            return workspace.open(url)
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        workspace.open([url], withApplicationAt: chrome, configuration: configuration)
        return true
    }
}
