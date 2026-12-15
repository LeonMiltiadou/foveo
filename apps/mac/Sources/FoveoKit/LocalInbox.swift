import Foundation

/// The loopback hub on this Mac (`127.0.0.1:47832`). Eyes uses it when the inbox is "This Mac"; Hands
/// uses it in every mode, so agents on this Mac reach `hands_*` even while Eyes is paired to another machine.
@MainActor
final class LocalInbox {
    static let shared = LocalInbox()
    private let directory: URL
    private let port: UInt16
    /// Tests run an ephemeral hub in a temporary folder; the app checks it is the real, installed Foveo.
    private let isolated: Bool
    private var owner: LocalHub?
    private var ownerURL: URL?
    private var starting: Task<BridgeClient, Error>?
    /// Another process (the Node daemon) answers on the hub port, so Hands joins it as an executor.
    private(set) var isNodeOwned = false
    /// Who serves Hands on the hub this starts. Not stored at init: `HandsService.shared` reads `LocalInbox.shared`.
    var hands: @MainActor () -> HandsService = { HandsService.shared }

    init(directory: URL = LocalInboxStore.directory, port: UInt16 = 47832, isolated: Bool = false) {
        self.directory = directory
        self.port = port
        self.isolated = isolated
    }

    /// Something answers on the loopback port: Foveo's own hub, or the Node daemon.
    var isRunning: Bool { owner != nil || isNodeOwned }
    /// The in-process hub, when Foveo owns the port.
    var hub: LocalHub? { owner }
    /// Where the hub answers.
    var url: URL? { ownerURL ?? (isNodeOwned ? URL(string: BridgeSettings.defaultURL) : nil) }

    func ready() async throws -> BridgeClient {
        if !isolated {
            guard Outside.allows("local-hub"), !AppIdentity.current.isDev,
                  Bundle.main.bundleIdentifier == AppIdentity.current.bundleID else { throw BridgeError.unreachable }
        }
        if let starting { return try await starting.value }
        let task = Task {
            let hub = LocalHub(directory: directory)
            let token = try await Task.detached { try hub.store.prepare() }.value
            if owner != nil, let ownerURL {
                // Already serving: hand back a client for it.
                let client = try BridgeClient(url: ownerURL, manualToken: token)
                try await client.checkHealth()
                return client
            }
            if port == 0 {
                // An ephemeral port is always free: nobody else can own it.
                return try await own(hub, token: token)
            }
            let url = try BridgeClient.endpoint("http://127.0.0.1:\(port)")
            let client = try BridgeClient(url: url, manualToken: token)
            do {
                try await client.verifyLocalBridge()
                isNodeOwned = owner == nil
            } catch let error as URLError where error.code == .cannotConnectToHost {
                return try await own(hub, token: token)
            }
            try await client.checkHealth()
            try Task.checkCancellation()
            return client
        }
        starting = task
        defer { starting = nil }
        return try await task.value
    }

    private func own(_ hub: LocalHub, token: String) async throws -> BridgeClient {
        try Task.checkCancellation()
        let url = try await hub.start(port: port, preparedToken: token)
        if Task.isCancelled { hub.stop(); throw CancellationError() }
        owner = hub
        ownerURL = url
        isNodeOwned = false
        hands().install(on: hub)
        let client = try BridgeClient(url: url, manualToken: token)
        try await client.checkHealth()
        return client
    }

    func stop() {
        starting?.cancel()
        owner?.stop()
        owner = nil
        ownerURL = nil
        isNodeOwned = false
        hands().hubStopped()
    }
}
