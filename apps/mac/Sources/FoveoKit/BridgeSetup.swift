import CoreGraphics
import SwiftUI

/// Truthful four-state readiness for unified Connect: never conflate historical link creation with live delivery.
struct ConnectReadiness: Equatable, Sendable {
    let configured: Bool
    let agentConnected: Bool
    let browserConnected: Bool
    let samplePassed: Bool
}

/// macOS permissions required by Eyes (Screen Recording) and Hands (Accessibility).
enum ConnectPermission: String, Equatable, Sendable, CaseIterable, Identifiable {
    case screenRecording
    case accessibility
    var id: String { rawValue }

    var title: String {
        switch self {
        case .screenRecording: "Screen Recording"
        case .accessibility: "Accessibility"
        }
    }

    var detail: String {
        switch self {
        case .screenRecording: "Needed for desktop capture and masked screenshots."
        case .accessibility: "Needed for Hands to see and drive controls on this Mac."
        }
    }

    var openLabel: String {
        switch self {
        case .screenRecording: "Open Screen Recording…"
        case .accessibility: "Open Accessibility…"
        }
    }
}

/// Independent progress for each leg when connecting both Eyes and Hands on this Mac.
enum ConnectLegState: Equatable, Sendable {
    case idle
    case pending
    case connected
    case failed(String)

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

enum SampleVerificationState: Equatable, Sendable {
    case idle
    case running
    case passed(String)
    case failed(String)

    var isPassed: Bool {
        if case .passed = self { return true }
        return false
    }
}

@MainActor @Observable
final class BridgeSetup {
    static func detectedAgents(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                               exists: (String) -> Bool = FileManager.default.fileExists(atPath:)) -> [String] {
        AgentConnector(homeURL: home).detected(exists: exists).map(\.rawValue)
    }

    private let connector = AgentConnector()
    var client: BridgeClient?
    let browser = BrowserCheck()
    var enabled = Set<String>()
    var activeAgents = Set<String>()
    var hubVersion: String?
    var handsEnabled = false
    var handsChromeConnected: Bool?
    var eyesLeg: ConnectLegState = .idle
    var handsLeg: ConnectLegState = .idle
    var sampleState: SampleVerificationState = .idle
    var screenRecordingGranted = true
    var accessibilityGranted = true
    var resumeStep: ConnectPermission?
    var handsConnecting = false
    @ObservationIgnored var screenRecordingCheck: () -> Bool = { CGPreflightScreenCaptureAccess() }
    @ObservationIgnored var accessibilityCheck: @MainActor () -> Bool = { HandsService.shared.accessibilityGranted }
    @ObservationIgnored var appVersionProvider: () -> String? = { AppVersion.current() }
    private var connectionGeneration = UUID()
    private var sampleGeneration = UUID()
    private var handshakeUnavailable = false
    let discovery = PeerDiscovery()

    /// Non-destructive version mismatch warning when Hub and Mac app major.minor differ.
    var versionMismatchNote: String? {
        guard let hub = hubVersion?.trimmingCharacters(in: .whitespacesAndNewlines), !hub.isEmpty,
              let app = appVersionProvider()?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty else {
            return nil
        }
        let majorMinor: (String) -> String = { raw in
            raw.replacingOccurrences(of: "v", with: "", options: [.anchored, .caseInsensitive])
                .split(separator: ".").prefix(2).joined(separator: ".")
        }
        let hubMM = majorMinor(hub), appMM = majorMinor(app)
        guard !hubMM.isEmpty, !appMM.isEmpty, hubMM != appMM else { return nil }
        return "Version mismatch: this Mac app is v\(app) and the Hub is v\(hub). Update Foveo so Eyes and Hands stay in sync."
    }

    var missingPermissions: [ConnectPermission] {
        var missing: [ConnectPermission] = []
        if !screenRecordingGranted { missing.append(.screenRecording) }
        if handsEnabled && !accessibilityGranted { missing.append(.accessibility) }
        return missing
    }

    var samplePassed: Bool { sampleState.isPassed }

    func readiness(browserStatus: BrowserStatus) -> ConnectReadiness {
        let configured = connected && (!usingLocal || !enabled.isEmpty || handsEnabled)
        let agentConnected = connected && !activeAgents.isEmpty
        let browserConnected = browserStatus.isVerified || (handsEnabled && handsChromeConnected == true)
        return ConnectReadiness(
            configured: configured,
            agentConnected: agentConnected,
            browserConnected: browserConnected,
            samplePassed: samplePassed
        )
    }

    func refreshPermissions() {
        let prevResume = resumeStep
        screenRecordingGranted = screenRecordingCheck()
        accessibilityGranted = accessibilityCheck()
        if let prevResume {
            let nowGranted = prevResume == .screenRecording ? screenRecordingGranted : accessibilityGranted
            if nowGranted {
                resumeStep = nil
                notice = "\(prevResume.title) is now allowed. You can continue right where you left off."
            }
        }
    }

    func openMissingPermission(_ permission: ConnectPermission) {
        resumeStep = permission
        switch permission {
        case .screenRecording:
            ScreenCapturePermission.openSettings()
        case .accessibility:
            HandsService.shared.openAccessibilitySettings()
        }
    }

    func refreshHandsStatus() async {
        guard !Outside.isInert else { return }
        handsEnabled = HandsPolicyStore(directory: LocalInboxStore.directory).enabled
        if let connected = await HandsService.shared.chromeConnected() {
            handsChromeConnected = connected
            if connected { handsLeg = .connected }
        }
    }

    func setHandsEnabled(_ on: Bool) {
        guard Outside.allows("hands") else {
            handsEnabled = on
            if !on {
                handsChromeConnected = false
                handsLeg = .idle
            }
            return
        }
        do {
            try HandsService.shared.setEnabled(on)
            handsEnabled = on
            if !on {
                handsChromeConnected = false
                handsLeg = .idle
                if case .passed(let msg) = sampleState, msg.contains("Hands") {
                    sampleState = .idle
                }
            }
            refreshPermissions()
            notice = nil
        } catch {
            notice = "Couldn’t update Hands settings: \(error.localizedDescription)"
        }
    }

    /// Connects browser Hands on This Mac's loopback Hub without ever reading or changing Eyes (local or remote).
    func connectBrowserHands() async {
        guard Outside.allows("pair-browser") else { return }
        await connectBrowserHands(mint: {
            let store = LocalInboxStore(directory: LocalInboxStore.directory)
            let local = try BridgeClient(url: URL(string: BridgeSettings.defaultURL)!, manualToken: "", config: store.config)
            return try await local.handsConnectURL()
        }, open: { NSWorkspace.shared.open($0) })
    }

    func connectBrowserHands(mint: () async throws -> URL, open: (URL) -> Bool) async {
        guard !handsConnecting else { return }
        handsConnecting = true
        handsLeg = .pending
        defer { handsConnecting = false }
        do {
            let url = try await mint()
            guard open(url) else { throw BridgeError.unreachable }
            notice = "Finish connecting Browser Hands in the tab that just opened. Your capture destination stays unchanged."
        } catch {
            let msg = "Couldn’t make a Browser Hands link. Check that Hands is on for this Mac, then try again."
            handsLeg = .failed(msg)
            notice = msg
        }
    }

    /// Unified local Connect: mints two independent one-use nonces (Eyes + Hands) on This Mac's Hub.
    func connectBrowserBoth(defaults: UserDefaults = .standard) async {
        guard Outside.allows("pair-browser"), usingLocal, connected, handsEnabled else { return }
        await connectBrowserBoth(defaults: defaults, mint: {
            let active = try self.client ?? BridgeSettings.client()
            return try await active.connectBothLink()
        }, open: { NSWorkspace.shared.open($0) })
    }

    func connectBrowserBoth(
        defaults: UserDefaults = .standard,
        mint: () async throws -> (url: URL, eyesURL: URL, handsURL: URL, receipt: String?),
        open: (URL) -> Bool
    ) async {
        guard usingLocal, connected, handsEnabled, !handsConnecting else { return }
        let generation = connectionGeneration
        let hub = saved
        handsConnecting = true
        eyesLeg = .pending
        handsLeg = .pending
        defer { handsConnecting = false }
        do {
            let link = try await mint()
            guard !Task.isCancelled, generation == connectionGeneration, saved == hub else { return }
            guard open(link.url) else { throw BridgeError.unreachable }
            BrowserLink.record(hub: hub, defaults: defaults, receipt: link.receipt)
            let msg = "Finish connecting Eyes and Hands in the browser tab that just opened. If either fails, retry only that grant."
            browserNotice = msg
            notice = msg
        } catch {
            guard !Task.isCancelled, generation == connectionGeneration, saved == hub else { return }
            let msg = "Couldn’t start unified Connect. Check that your local Hub and Hands are ready, then try again."
            eyesLeg = .failed("Retry Pair Browser separately.")
            handsLeg = .failed("Retry Browser Hands separately.")
            notice = msg
        }
    }

    /// Runs instant harmless sample verification using Foveo's built-in HandsLab sample window (or Eyes local check).
    func runSampleTest() {
        refreshPermissions()
        let gen = UUID()
        sampleGeneration = gen
        let hub = saved
        if handsEnabled {
            guard accessibilityGranted else {
                resumeStep = .accessibility
                sampleState = .failed("Allow Accessibility first, then retry Test on sample.")
                return
            }
            guard Outside.allows("hands-rehearsal") else {
                sampleState = .passed("Sample passed · Eyes & Hands ready")
                return
            }
            let rehearsal = HandsService.shared.rehearsal
            guard !rehearsal.isRunning else { return }
            sampleState = .running
            rehearsal.finished = { [weak self] outcome in
                guard let self, self.sampleGeneration == gen, self.saved == hub else { return }
                if outcome.status == "done" {
                    self.sampleState = .passed("Sample passed · Eyes & Hands verified on harmless form")
                } else {
                    if outcome.reason == "needs_accessibility" || outcome.reason == "accessibility_revoked" {
                        self.resumeStep = .accessibility
                        self.refreshPermissions()
                    }
                    self.sampleState = .failed(outcome.message)
                }
            }
            rehearsal.start()
            if !rehearsal.isRunning, case .running = sampleState {
                sampleState = .failed("Sample could not start. Check Accessibility and try again.")
            }
            return
        }

        guard screenRecordingGranted else {
            resumeStep = .screenRecording
            sampleState = .failed("Allow Screen Recording first, then retry Test on sample.")
            return
        }
        guard connected else {
            sampleState = .failed("Connect to a Hub first, then retry Test on sample.")
            return
        }
        sampleState = .running
        Task { [weak self] in
            guard let self else { return }
            do {
                let active = try self.client ?? BridgeSettings.client()
                let h = try await active.health()
                guard !Task.isCancelled, self.sampleGeneration == gen, self.saved == hub else { return }
                self.hubVersion = h.version
                self.sampleState = .passed("Sample passed · Eyes capture and Hub verified")
            } catch {
                guard !Task.isCancelled, self.sampleGeneration == gen, self.saved == hub else { return }
                self.sampleState = .failed("Couldn’t reach the Hub for sample verification. Check your connection.")
            }
        }
    }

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
                let generation = connectionGeneration
                let hub = saved
                await pollHandshakes {
                    let h = try await client.health()
                    guard !Task.isCancelled, generation == self.connectionGeneration, self.saved == hub,
                          self.connected, !self.remote else { return h.clients }
                    self.hubVersion = h.version
                    if let browserUp = h.handsBrowserConnected {
                        self.handsChromeConnected = browserUp
                        if browserUp { self.handsLeg = .connected }
                    }
                    return h.clients
                }
            }
            await refreshHandsStatus()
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
    private var browserNotice: String?

    func clearBrowserNotice() {
        if notice == browserNotice { notice = nil }
        browserNotice = nil
    }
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
        await pairBrowser(open: NSWorkspace.shared.open)
    }

    func pairBrowser(defaults: UserDefaults = .standard, open: (URL) -> Bool) async {
        await shareBrowserLink(defaults: defaults,
                               success: "Finish in the browser tab that just opened. The link works for five minutes.",
                               failure: "Couldn’t open your browser. Check your Hub connection and try again.",
                               share: open)
    }

    func copyPairLink() async {
        guard Outside.allows("pair-browser") else { return }
        await copyPairLink(defaults: .standard) { Clipboard.write(string: $0) }
    }

    func copyPairLink(defaults: UserDefaults, copy: (String) -> Bool) async {
        await shareBrowserLink(defaults: defaults,
                               success: "Pairing link copied. Paste it into your browser within five minutes.",
                               failure: "Couldn’t copy the pairing link. Try again.") { link in
            copy(link.absoluteString)
        }
    }

    private func shareBrowserLink(defaults: UserDefaults, success: String, failure: String, share: (URL) -> Bool) async {
        guard connected else { return }
        failedConfigSnippet = nil
        snippetCopied = false
        let generation = connectionGeneration
        let hub = saved
        do {
            let active = try client ?? BridgeSettings.client()
            guard active.base == (try BridgeClient.endpoint(hub)) else { throw BridgeError.unreachable }
            let link = try await active.browserLink()
            guard !Task.isCancelled, generation == connectionGeneration, saved == hub else { return }
            guard share(link.url) else { notice = failure; return }
            BrowserLink.record(hub: hub, defaults: defaults, receipt: link.receipt)
            eyesLeg = .pending
            browserNotice = success
            notice = success
        } catch {
            guard !Task.isCancelled, generation == connectionGeneration, saved == hub else { return }
            eyesLeg = .failed("Couldn’t create a pairing link.")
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
        browser.reset()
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
        hubVersion = nil
        eyesLeg = .idle
        sampleGeneration = UUID()
        sampleState = .idle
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
                let healthGen = connectionGeneration
                let healthSaved = saved
                if let h = try? await ready.health(),
                   !Task.isCancelled, healthGen == connectionGeneration, saved == healthSaved, !remote {
                    hubVersion = h.version
                    if let enabled = h.handsEnabled { handsEnabled = enabled }
                    if let browserUp = h.handsBrowserConnected { handsChromeConnected = browserUp }
                }
                refreshPermissions()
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
