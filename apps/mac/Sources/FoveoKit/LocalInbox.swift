import Foundation

@MainActor
final class LocalInbox {
    static let shared = LocalInbox()
    private var owner: LocalHub?
    private var starting: Task<BridgeClient, Error>?
    /// Another process (the Node daemon) answers on the hub port, so Hands joins it as an executor.
    private(set) var isNodeOwned = false

    func ready() async throws -> BridgeClient {
        guard Outside.allows("local-hub"), !AppIdentity.current.isDev,
              Bundle.main.bundleIdentifier == AppIdentity.current.bundleID else { throw BridgeError.unreachable }
        if let starting { return try await starting.value }
        let task = Task {
            let url = try BridgeClient.endpoint(BridgeSettings.defaultURL)
            let hub = LocalHub(directory: LocalInboxStore.directory)
            let token = try await Task.detached { try hub.store.prepare() }.value
            let client = try BridgeClient(url: url, manualToken: token)
            do {
                try await client.verifyLocalBridge()
                isNodeOwned = owner == nil
            } catch let error as URLError where error.code == .cannotConnectToHost {
                try Task.checkCancellation()
                _ = try await hub.start(port: 47832, preparedToken: token)
                if Task.isCancelled { hub.stop(); throw CancellationError() }
                owner = hub
                isNodeOwned = false
                HandsService.shared.install(on: hub)
            }
            try await client.checkHealth()
            try Task.checkCancellation()
            return client
        }
        starting = task
        defer { starting = nil }
        return try await task.value
    }

    func stop() {
        starting?.cancel()
        owner?.stop()
        owner = nil
        HandsService.shared.hubStopped()
    }
}
