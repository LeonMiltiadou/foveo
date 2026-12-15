import Foundation
import CryptoKit

package enum BridgeError: LocalizedError, Equatable {
    case address, remoteAddress, keychain, notPaired(local: Bool), unauthorized, unreachable, image, pngLimit, batchLimit, rejected

    package var errorDescription: String? {
        switch self {
        case .address: "Check the address in Settings → Connections."
        case .remoteAddress: "Enter the HTTPS address of the machine running Foveo."
        case .keychain: "Allow Keychain access so Foveo can connect to your agent."
        case .notPaired(true): "Open Settings → Connections to connect an agent on this Mac."
        case .notPaired(false): "Pair your remote machine in Settings → Connections."
        case .unauthorized: "Reconnect your inbox in Settings → Connections."
        case .unreachable: "Can’t reach your Hub. Check Settings → Connections."
        case .image: "Couldn’t read an image or its edits. Check each screenshot before sharing."
        case .pngLimit: "A PNG exceeds 18 MiB. Capture a smaller area."
        case .batchLimit: "The request exceeds 24 MiB. Send fewer or smaller screenshots."
        case .rejected: "Foveo couldn’t complete the request. Check your connection and try again."
        }
    }
}

package enum HubIdentity {
    package static func proof(_ token: String, challenge: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data("foveo-identify:\(challenge)".utf8),
                                        using: SymmetricKey(data: Data(token.utf8)))
            .map { String(format: "%02x", $0) }.joined()
    }

    package static func matches(_ provided: String, _ expected: String) -> Bool {
        guard provided.utf8.count == expected.utf8.count else { return false }
        return zip(provided.utf8, expected.utf8).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// Never forward custom authentication headers or captures through a redirect.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

package struct BridgeClient: Sendable {
    package static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
    // A discovery request must never inherit a paired session's cookies or credentials.
    package static let discoverySession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    package let base: URL
    package let token: String

    package static func local(_ url: URL) -> Bool {
        ["127.0.0.1", "localhost", "[::1]"].contains(url.host?.lowercased())
    }

    package static func endpoint(_ address: String) throws -> URL {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines), encodingInvalidCharacters: false),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              (1...65535).contains(url.port ?? 80),
              url.scheme == "https" || (url.scheme == "http" && local(url)) else { throw BridgeError.address }
        return url
    }

    package init(url: URL, manualToken: String, config: URL = Self.directory
        .appendingPathComponent("config.json")) throws {
        base = try Self.endpoint(url.absoluteString)
        var value = manualToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty && Self.local(url) {
            struct Pairing: Decodable { let token: String }
            if let data = try? Data(contentsOf: config), let pairing = try? JSONDecoder().decode(Pairing.self, from: data) {
                value = pairing.token.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        guard !value.isEmpty, value.rangeOfCharacter(from: .controlCharacters) == nil else { throw BridgeError.notPaired(local: Self.local(url)) }
        token = value
    }

    package enum TailscalePairError: Error { case unavailable }

    package static func pairViaTailscale(base: URL, label: String) async throws -> Self {
        let url = try endpoint(base.absoluteString)
        var request = URLRequest(url: url.appendingPathComponent("pair/tailscale"), timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["label": label])
        let (data, response) = try await discoverySession.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 403, 404: throw TailscalePairError.unavailable
        case 200:
            struct Pair: Decodable { let ok: Bool; let token: String }
            guard let pair = try? JSONDecoder().decode(Pair.self, from: data), pair.ok,
                  pair.token.trimmingCharacters(in: .whitespacesAndNewlines).count >= 16,
                  pair.token.rangeOfCharacter(from: .controlCharacters) == nil else { throw BridgeError.rejected }
            // Keep the credential bound to the machine selected in discovery.
            return try Self(url: url, manualToken: pair.token)
        default: throw BridgeError.rejected
        }
    }

    private static let queryUnreserved = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))

    package func request(_ path: String, query: [URLQueryItem] = [], body: Data? = nil) -> URLRequest {
        var endpoint = base.appendingPathComponent(path)
        if !query.isEmpty, var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) {
            components.percentEncodedQueryItems = query.map { item in
                let name = item.name.addingPercentEncoding(withAllowedCharacters: Self.queryUnreserved) ?? item.name
                let value = item.value?.addingPercentEncoding(withAllowedCharacters: Self.queryUnreserved)
                return URLQueryItem(name: name, value: value)
            }
            if let resolved = components.url { endpoint = resolved }
        }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: body == nil ? 5 : 30)
        request.setValue(token, forHTTPHeaderField: "X-Foveo-Token")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return request
    }

    package static var directory: URL {
        let env = ProcessInfo.processInfo.environment
        if let path = [env["FOVEO_DIR"], env["FOVEO_HOME"]].compactMap({ $0 }).first(where: { !$0.isEmpty }) {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".foveo")
    }

    package func verifyLocalBridge() async throws {
        let challenge = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var request = URLRequest(url: base.appendingPathComponent("identify")
            .appending(queryItems: [URLQueryItem(name: "challenge", value: challenge)]), timeoutInterval: 2)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await Self.session.data(for: request)
        struct Identity: Decodable { let service: String; let proof: String }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let item = try? JSONDecoder().decode(Identity.self, from: data), item.service == "foveo",
              HubIdentity.matches(item.proof, HubIdentity.proof(token, challenge: challenge))
        else { throw BridgeError.unauthorized }
    }

    // A local Claude Desktop server uses newline-delimited JSON. No secrets in process arguments.
    package func relay(_ line: String) async throws -> Data? {
        var sessionID: String?
        return try await relay(line, sessionID: &sessionID)
    }

    package func relay(_ line: String, sessionID: inout String?) async throws -> Data? {
        var outbound = request("mcp", body: Data(line.utf8))
        outbound.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        outbound.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        let (data, response) = try await Self.session.data(for: outbound)
        if let next = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Mcp-Session-Id") {
            sessionID = next
        } else if (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Foveo-Session") == "unknown" {
            // The hub restarted and forgot this session.
            sessionID = nil
        }
        if (response as? HTTPURLResponse)?.statusCode == 202 { return nil }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BridgeError.rejected }
        if response.mimeType == "text/event-stream" {
            let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            guard let event = lines.first(where: { $0.hasPrefix("data:") }) else { throw BridgeError.rejected }
            return Data(event.dropFirst(5).utf8)
        }
        return data
    }

    package static func serveDesktop() async throws {
        let port = ProcessInfo.processInfo.environment["FOVEO_PORT"].flatMap(UInt16.init) ?? 47832
        let client = try await connectLocalForDesktop(port: port)
        try await client.runRelay()
    }

    package static func connectLocalForDesktop(
        port: UInt16 = 47832,
        config: URL = Self.directory.appendingPathComponent("config.json"),
        launchApp: () -> Void = { launchFoveoAppInBackground() },
        retryDelaysMs: [UInt64] = [250, 400, 500, 750, 1000, 1000, 1100]
    ) async throws -> BridgeClient {
        let url = try BridgeClient.endpoint("http://127.0.0.1:\(port)")
        func attempt() async throws -> BridgeClient {
            let client = try BridgeClient(url: url, manualToken: "", config: config)
            try await client.verifyLocalBridge()
            return client
        }
        do {
            return try await attempt()
        } catch let initialError {
            guard shouldAutoLaunch(for: initialError) else { throw initialError }
            launchApp()
            var lastError: Error = initialError
            for delay in retryDelaysMs {
                try await Task.sleep(for: .milliseconds(delay))
                do {
                    return try await attempt()
                } catch {
                    lastError = error
                }
            }
            throw lastError
        }
    }

    private static func shouldAutoLaunch(for error: Error) -> Bool {
        if let bridgeError = error as? BridgeError {
            return bridgeError == .notPaired(local: true) || bridgeError == .unreachable
        }
        if let urlError = error as? URLError {
            return [.cannotConnectToHost, .timedOut, .networkConnectionLost].contains(urlError.code)
        }
        return false
    }

    package static func appBundleURL(for executablePath: String) -> URL? {
        guard !executablePath.isEmpty else { return nil }
        let execURL = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath()
        let macOS = execURL.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        let bundle = contents.deletingLastPathComponent()
        guard macOS.lastPathComponent == "MacOS",
              contents.lastPathComponent == "Contents",
              bundle.pathExtension == "app" else { return nil }
        return bundle
    }

    private static func launchFoveoAppInBackground(executablePath: String = CommandLine.arguments.first ?? "") {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        if let bundle = appBundleURL(for: executablePath) {
            process.arguments = ["-g", bundle.path]
        } else {
            process.arguments = ["-g", "-a", "Foveo"]
        }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            // Retry loop will surface the connection error cleanly if launch failed.
        }
    }

    private func runRelay() async throws {
        var sessionID: String?
        var heartbeat: Task<Void, Never>?
        let output = RelayOutput()
        // Hands flipped on or off: tell the client its tool list changed, so it lists again without a restart.
        let watch = HandsToolsWatch(policy: Self.directory.appendingPathComponent("hands.json")) {
            output.notifyIfReady(Self.toolsChanged)
        }
        watch.start()
        defer { watch.stop() }
        // The client's own `initialize`, replayed once Foveo's hub is back after it went away (Hands turned
        // off while Eyes uses another machine stops it), so the hub knows the client again.
        var hello: String?
        var lost = false
        do {
            while let line = readLine() {
                let message = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
                if message?["method"] as? String == "initialize" { hello = line; lost = false }
                let previous = sessionID
                let listing = message?["method"] as? String == "tools/list"
                let policy = listing ? watch.current() : nil
                if lost, let hello {
                    var fresh: String?
                    if (try? await relay(hello, sessionID: &fresh)) != nil, fresh != nil {
                        sessionID = fresh
                        lost = false
                    }
                }
                var data: Data?
                do {
                    data = try await relay(line, sessionID: &sessionID)
                } catch let error as URLError where Self.hubGone(error) {
                    // Answer, and keep the client connected: the hub comes back when Hands or Foveo does.
                    lost = true
                    if let id = message?["id"] { try output.write(Self.unreachable(id)) }
                    continue
                }
                if sessionID == nil, previous != nil, let hello {
                    // The hub came back between requests and forgot the client: introduce it again.
                    var fresh: String?
                    if (try? await relay(hello, sessionID: &fresh)) != nil { sessionID = fresh }
                    if sessionID == nil {
                        lost = true
                    } else if listing {
                        // Listing is safe to repeat: list again under the new session, so the hub records what
                        // this client can now see. If the hub goes again meanwhile, keep the first answer and
                        // reintroduce the client on its next request.
                        do {
                            data = try await relay(line, sessionID: &sessionID)
                        } catch let error as URLError where Self.hubGone(error) {
                            lost = true
                        }
                    }
                }
                if let id = sessionID, id != previous {
                    heartbeat?.cancel()
                    if let previous { await closeSession(previous) }
                    heartbeat = Task { await keepAlive(id) }
                    output.ready()
                }
                guard let data else { continue }
                if listing { watch.listed(from: policy) }
                let reply = try JSONSerialization.jsonObject(with: data)
                let compact = try JSONSerialization.data(withJSONObject: reply, options: .withoutEscapingSlashes)
                try output.write(compact + Data([10]))
            }
        } catch {
            heartbeat?.cancel()
            if let sessionID { await closeSession(sessionID) }
            throw error
        }
        heartbeat?.cancel()
        if let sessionID { await closeSession(sessionID) }
    }

    package static let toolsChanged = Data(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#.utf8) + Data([10])

    static func hubGone(_ error: URLError) -> Bool {
        [.cannotConnectToHost, .networkConnectionLost, .timedOut, .notConnectedToInternet].contains(error.code)
    }

    static func unreachable(_ id: Any) throws -> Data {
        let reply: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": [
            "code": -32000, "message": "Foveo isn't answering on this Mac. Open Foveo, or turn Hands back on in Settings → Hands."]]
        return try JSONSerialization.data(withJSONObject: reply, options: .withoutEscapingSlashes) + Data([10])
    }

    // Keep the idle stdio client visible without writing heartbeat replies to its stdout.
    package func keepAlive(_ id: String, interval: Duration = .seconds(300)) async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: interval) } catch { return }
            var ping = request("mcp", body: Data(#"{"jsonrpc":"2.0","id":"foveo-heartbeat","method":"ping"}"#.utf8))
            ping.setValue(id, forHTTPHeaderField: "Mcp-Session-Id")
            ping.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            do {
                try await verifyLocalBridge()
                _ = try await Self.session.data(for: ping)
            } catch { continue }
        }
    }

    private func closeSession(_ id: String) async {
        var end = request("mcp")
        end.httpMethod = "DELETE"
        end.setValue(id, forHTTPHeaderField: "Mcp-Session-Id")
        end.timeoutInterval = 2
        _ = try? await Self.session.data(for: end)
    }
}

/// The relay's stdout. Replies and notifications never interleave, and nothing is pushed before the
/// client has a session (its `initialize` went through).
private final class RelayOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var initialized = false

    func ready() { lock.withLock { initialized = true } }

    func write(_ data: Data) throws {
        try lock.withLock { try FileHandle.standardOutput.write(contentsOf: data) }
    }

    func notifyIfReady(_ data: Data) {
        lock.withLock {
            guard initialized else { return }
            try? FileHandle.standardOutput.write(contentsOf: data)
        }
    }
}

/// Watches `~/.foveo/hands.json` for Hands being turned on or off: one `stat` every couple of seconds, and a
/// read only when the file changed. Any change to its contents counts: the hub validates the policy before
/// it shows the Hands tools, so a stricter check here could miss a change, and a spare notice only makes
/// the client list its tools once more. Calls `changed` on its own queue.
package final class HandsToolsWatch: @unchecked Sendable {
    private let policy: URL
    private let interval: DispatchTimeInterval
    private let changed: @Sendable () -> Void
    private let queue = DispatchQueue(label: "foveo.mcp.hands-watch", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var stamp: String?
    private var contents: Data?

    package init(policy: URL, interval: DispatchTimeInterval = .seconds(2), changed: @escaping @Sendable () -> Void) {
        self.policy = policy
        self.interval = interval
        self.changed = changed
        stamp = Self.stamp(policy)
        contents = try? Data(contentsOf: policy)
    }

    private static func stamp(_ file: URL) -> String? {
        var info = stat()
        guard stat(file.path, &info) == 0 else { return nil }
        return "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec):\(info.st_size):\(info.st_ino)"
    }

    package func start() {
        queue.sync {
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(500))
            timer.setEventHandler { [weak self] in self?.check() }
            timer.resume()
            self.timer = timer
        }
    }

    package func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
    }

    /// The policy as it is now, read just before the relay forwards a `tools/list`.
    package func current() -> Data? {
        queue.sync { try? Data(contentsOf: policy) }
    }

    /// The client now holds a list built from `before`: later ticks compare against that, so a policy that
    /// flipped and flipped back while the list was served still tells the client to list again.
    package func listed(from before: Data?) {
        queue.sync {
            contents = before
            stamp = nil
        }
    }

    /// One tick: true when the policy's contents changed since the last one.
    @discardableResult
    package func check() -> Bool {
        let now = Self.stamp(policy)
        guard now != stamp else { return false }
        stamp = now
        let next = try? Data(contentsOf: policy)
        guard next != contents else { return false }
        contents = next
        changed()
        return true
    }
}
