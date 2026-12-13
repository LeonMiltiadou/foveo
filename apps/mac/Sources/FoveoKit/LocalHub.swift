import Foundation
import Network

/// One request per connection. The listener, connections, pairing state and store operations
/// all run on the same queue. No capture decoding, file locking or I/O on the main actor.
final class LocalHub: @unchecked Sendable {
    let store: LocalInboxStore
    private let queue = DispatchQueue(label: "foveo.local-inbox")
    private var listener: NWListener?
    private var connections = [ObjectIdentifier: NWConnection]()
    private var routes: HubRoutes?

    init(directory: URL) { store = LocalInboxStore(directory: directory) }

    // NWListener can deliver multiple terminal states. Consume the continuation once on queue.
    private final class Startup: @unchecked Sendable {
        var pending: CheckedContinuation<URL, Error>?
        init(_ pending: CheckedContinuation<URL, Error>) { self.pending = pending }
    }

    func start(port: UInt16 = 0, preparedToken: String? = nil) async throws -> URL {
        // Tests may only create an isolated, ephemeral loopback listener.
        let isolated = port == 0 && store.directory.resolvingSymlinksInPath().path.hasPrefix(
            FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path + "/")
        let allowed = await MainActor.run { Outside.allows("local-hub") }
        guard isolated || allowed else { throw BridgeError.unreachable }
        let advertise = await MainActor.run { !isolated && Outside.allows("peer-discovery") }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    guard self.listener == nil else { throw InboxError.busy }
                    let token = try preparedToken ?? self.store.prepare()
                    let parameters = NWParameters.tcp
                    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
                    let server = try NWListener(using: parameters)
                    self.listener = server
                    server.newConnectionHandler = { [weak self] in self?.accept($0) }
                    let startup = Startup(continuation)
                    server.stateUpdateHandler = { [weak self, weak server] state in
                        guard let pending = startup.pending else { return }
                        switch state {
                        case .ready:
                            startup.pending = nil
                            guard let port = server?.port?.rawValue, let self else {
                                pending.resume(throwing: BridgeError.unreachable)
                                return
                            }
                            let routes = HubRoutes(port: port, store: self.store, token: token)
                            self.routes = routes
                            // Start local service first. Discovery must never block local AI.
                            if advertise { server?.service = NWListener.Service(name: nil, type: "_foveo._tcp") }
                            pending.resume(returning: routes.base)
                        case .failed, .cancelled, .waiting:
                            startup.pending = nil
                            server?.cancel()
                            pending.resume(throwing: BridgeError.unreachable)
                        default: break
                        }
                    }
                    server.start(queue: self.queue)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for connection in connections.values { connection.cancel() }
            connections.removeAll()
            routes = nil
        }
    }

    private func accept(_ connection: NWConnection) {
        guard connections.count < 32, listener != nil else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.connections.removeValue(forKey: id)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 30) { [weak connection] in connection?.cancel() }
        receive(connection, HubRequest())
    }

    private func receive(_ connection: NWConnection, _ request: HubRequest) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, done, error in
            guard let self, let routes = self.routes, error == nil, let chunk else { connection.cancel(); return }
            let response: HubResponse
            do {
                if try request.append(chunk) {
                    response = try routes.respond(to: request)
                } else if !done {
                    return self.receive(connection, request)
                } else { response = .error(400) }
            } catch BridgeError.batchLimit { response = .error(413) }
            catch InboxError.busy { response = .error(503) }
            catch { response = .error(400) }
            connection.send(content: response.bytes(origin: request.allowedOrigin), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}

final class HubRequest {
    private(set) var headers = [String: String]()
    private(set) var method = ""
    private(set) var url = URLComponents()
    private var data = Data()
    private var length: Int?
    var allowedOrigin: String?

    func append(_ chunk: Data) throws -> Bool {
        data.append(chunk)
        if length == nil {
            guard let split = data.range(of: Data("\r\n\r\n".utf8)) else {
                guard data.count <= 16384 else { throw InboxError.invalid }
                return false
            }
            guard split.lowerBound <= 16384, let head = String(data: data[..<split.lowerBound], encoding: .utf8)
            else { throw InboxError.invalid }
            let lines = head.components(separatedBy: "\r\n")
            let first = lines[0].split(separator: " ")
            guard first.count == 3, first[1].hasPrefix("/"), let target = URLComponents(string: String(first[1])),
                  target.host == nil, target.fragment == nil else { throw InboxError.invalid }
            method = String(first[0])
            url = target
            for line in lines.dropFirst() {
                guard let index = line.firstIndex(of: ":") else { throw InboxError.invalid }
                let key = line[..<index].lowercased()
                let value = line[line.index(after: index)...].trimmingCharacters(in: .whitespaces)
                guard !key.isEmpty, headers[key] == nil, !key.contains(" "),
                      value.rangeOfCharacter(from: .controlCharacters) == nil else { throw InboxError.invalid }
                headers[key] = value
            }
            guard headers["transfer-encoding"] == nil, let size = Int(headers["content-length"] ?? "0"),
                  size >= 0 else { throw InboxError.invalid }
            guard size <= DesktopBatch.requestLimit else { throw BridgeError.batchLimit }
            length = size
            data = Data(data[split.upperBound...])
        }
        guard let length, data.count <= length else { throw InboxError.invalid }
        return data.count == length
    }

    func json() throws -> JSONObject {
        guard !data.isEmpty else { return [:] }
        guard let object = try JSONSerialization.jsonObject(with: data) as? JSONObject else { throw InboxError.invalid }
        return object
    }
}

struct HubResponse {
    let status: Int
    var body = Data()
    var html = false
    var sessionID: String?

    static func json(_ value: JSONObject, _ status: Int = 200) throws -> Self {
        try Self(status: status, body: JSONSerialization.data(withJSONObject: value, options: .withoutEscapingSlashes))
    }

    static func error(_ status: Int) -> Self {
        let message = status == 429 ? "rate_limited" : HTTPURLResponse.localizedString(forStatusCode: status)
        return (try? json(["ok": false, "error": message], status)) ?? Self(status: status)
    }

    func bytes(origin: String?) -> Data {
        var lines = ["HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))",
                     "Content-Length: \(body.count)", "Connection: close", "Cache-Control: no-store",
                     "Content-Type: \(html ? "text/html" : "application/json"); charset=utf-8",
                     "Referrer-Policy: no-referrer", "X-Frame-Options: DENY", "X-Content-Type-Options: nosniff"]
        if let sessionID { lines.append("Mcp-Session-Id: \(sessionID)") }
        if html { lines.append("Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'") }
        if let origin {
            lines += ["Access-Control-Allow-Origin: \(origin)", "Vary: Origin",
                      "Access-Control-Allow-Methods: GET, POST, DELETE, OPTIONS",
                      "Access-Control-Allow-Headers: Content-Type, X-Foveo-Token, X-Pin-Token, Authorization, Mcp-Session-Id, MCP-Protocol-Version, Last-Event-ID"]
        }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body
    }
}
