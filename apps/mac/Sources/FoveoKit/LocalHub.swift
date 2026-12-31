import Foundation
import Network

/// One request per connection. The listener, connections, pairing state and store operations
/// all run on the same queue. No capture decoding, file locking or I/O on the main actor.
///
/// A route may answer at once, park its connection until it has an answer (a long poll), or turn the
/// connection into an event stream. Parked and streaming connections are counted apart from ordinary
/// requests, so they can never crowd out a health check, a capture or a stop.
final class LocalHub: @unchecked Sendable {
    let store: LocalInboxStore
    let limits: HubLimits
    private let queue = DispatchQueue(label: "foveo.local-inbox")
    private var listener: NWListener?
    private var links = [ObjectIdentifier: HubLink]()
    private var routes: HubRoutes?
    private var provider: HubRouteProvider?

    init(directory: URL, limits: HubLimits = .standard) {
        store = LocalInboxStore(directory: directory)
        self.limits = limits
    }

    /// Where `/v1/hands/*` is answered once Hands is served from Swift. Until a provider is installed
    /// those routes check origin, token and scope, then answer 404.
    func install(_ provider: HubRouteProvider?) {
        queue.sync {
            self.provider = provider
            routes?.provider = provider
        }
        provider?.observeTools { [weak self, weak provider] in
            guard let self else { return }
            self.queue.async {
                guard let provider, self.provider === provider else { return }
                self.routes?.notifyToolsChanged()
            }
        }
    }

    /// The MCP clients that have made a real handshake with this hub, most recent first.
    func mcpClients() -> [MCPClientSession] {
        queue.sync { routes?.mcpSessions ?? [] }
    }

    // NWListener can deliver multiple terminal states. Consume the continuation once on queue.
    private final class Startup: @unchecked Sendable {
        var pending: CheckedContinuation<URL, Error>?
        init(_ pending: CheckedContinuation<URL, Error>) { self.pending = pending }
    }

    func start(port: UInt16 = 0, preparedToken: String? = nil) async throws -> URL {
        // Tests may only create an isolated, ephemeral loopback listener.
        let isolated = port == 0 && store.directory.resolvingSymlinksInPath().path.hasPrefix(
            FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path + "/")
        // An isolated test hub never waits on the main actor for a check that does not apply to it.
        if !isolated {
            let allowed = await MainActor.run { Outside.allows("local-hub") }
            guard allowed else { throw BridgeError.unreachable }
        }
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
                            routes.provider = self.provider
                            self.routes = routes
                            DiagnosticLog.info("bridge", "local_hub.started", ["port": .int(Int(port))])
                            pending.resume(returning: routes.base)
                        case .failed, .cancelled, .waiting:
                            startup.pending = nil
                            server?.cancel()
                            DiagnosticLog.warn("bridge", "local_hub.failed", ["reason": .string("listener_unavailable")])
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
        let hadListener = queue.sync { () -> Bool in
            let active = listener != nil
            listener?.cancel()
            listener = nil
            for link in Array(links.values) { link.close(.shutdown) }
            links.removeAll()
            routes = nil
            return active
        }
        if hadListener {
            DiagnosticLog.info("bridge", "local_hub.stopped")
        }
    }

    private var shortCount: Int { links.values.filter { $0.phase == .reading || $0.phase == .responding }.count }
    private var longCount: Int { links.values.filter { $0.phase == .parked || $0.phase == .streaming }.count }

    private func accept(_ connection: NWConnection) {
        guard shortCount < limits.shortConnections, listener != nil else { connection.cancel(); return }
        let link = HubLink(connection, queue: queue, limits: limits)
        let id = ObjectIdentifier(link)
        links[id] = link
        link.onClosed = { [weak self] in self?.links.removeValue(forKey: id) }
        connection.stateUpdateHandler = { [weak link] state in
            switch state {
            case .failed, .cancelled: link?.close(.disconnected)
            default: break
            }
        }
        connection.start(queue: queue)
        link.armDeadline()
        receive(link, HubRequest())
    }

    private func receive(_ link: HubLink, _ request: HubRequest) {
        link.connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self, weak link] chunk, _, done, error in
            guard let self, let link, link.phase == .reading else { return }
            guard let routes = self.routes, error == nil, let chunk else { link.close(.disconnected); return }
            let outcome: HubOutcome
            do {
                if try request.append(chunk) {
                    outcome = try routes.respond(to: request)
                } else if !done {
                    return self.receive(link, request)
                } else { outcome = .response(.error(400)) }
            } catch BridgeError.batchLimit { outcome = .response(.error(413)) }
            catch InboxError.busy { outcome = .response(.error(503)) }
            catch { outcome = .response(.error(400)) }
            link.allowedOrigin = request.allowedOrigin
            self.deliver(outcome, on: link)
        }
    }

    private func deliver(_ outcome: HubOutcome, on link: HubLink) {
        switch outcome {
        case .response(let response):
            link.respond(response)
        case .parked(let timeout, let timeoutResponse, let attach):
            guard longCount < limits.longLived else { return link.respond(.error(503)) }
            link.park(timeout: timeout, timeoutResponse: timeoutResponse, attach: attach)
        case .stream(let attach):
            guard longCount < limits.longLived else { return link.respond(.error(503)) }
            link.stream(attach: attach)
        }
    }
}

final class HubRequest {
    private static let singleValueHeaders: Set<String> = [
        "host", "authorization", "x-foveo-token", "x-pin-token",
        "content-length", "transfer-encoding", "origin", "mcp-session-id"
    ]

    private(set) var headers = [String: String]()
    private(set) var method = ""
    private(set) var url = URLComponents()
    private var data = Data()
    private var rawChunked = Data()
    private var headersParsed = false
    private var isChunked = false
    private var length: Int?
    var allowedOrigin: String?
    /// For a stream that outlives the request: false once the caller's token has expired or been revoked.
    var revalidate: (() -> Bool)?
    /// The token the caller sent, once admitted. Read only on the hub queue.
    var credential: String?

    func append(_ chunk: Data) throws -> Bool {
        if !headersParsed {
            data.append(chunk)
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
                guard !key.isEmpty, !key.contains(" "),
                      value.rangeOfCharacter(from: .controlCharacters) == nil else { throw InboxError.invalid }
                if let existing = headers[key] {
                    guard !Self.singleValueHeaders.contains(key) else { throw InboxError.invalid }
                    headers[key] = existing + ", " + value
                } else {
                    headers[key] = value
                }
            }
            headersParsed = true
            let remainder = Data(data[split.upperBound...])
            if let te = headers["transfer-encoding"] {
                guard headers["content-length"] == nil,
                      te.trimmingCharacters(in: .whitespaces).lowercased() == "chunked" else { throw InboxError.invalid }
                isChunked = true
                data = Data()
                rawChunked = remainder
                return try decodeChunked()
            }
            guard let size = Int(headers["content-length"] ?? "0"), size >= 0 else { throw InboxError.invalid }
            guard size <= DesktopBatch.requestLimit else { throw BridgeError.batchLimit }
            length = size
            data = remainder
        } else if isChunked {
            rawChunked.append(chunk)
            return try decodeChunked()
        } else {
            data.append(chunk)
        }
        guard let length, data.count <= length else { throw InboxError.invalid }
        return data.count == length
    }

    private func decodeChunked() throws -> Bool {
        let crlf = Data("\r\n".utf8)
        while true {
            guard let lineEnd = rawChunked.range(of: crlf) else {
                guard rawChunked.count <= 1024 else { throw InboxError.invalid }
                return false
            }
            guard let sizeLine = String(data: rawChunked[..<lineEnd.lowerBound], encoding: .ascii) else {
                throw InboxError.invalid
            }
            let sizeHex = sizeLine.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !sizeHex.isEmpty, let chunkSize = Int(sizeHex, radix: 16), chunkSize >= 0 else {
                throw InboxError.invalid
            }
            if chunkSize == 0 {
                let afterZero = rawChunked[lineEnd.upperBound...]
                if afterZero.starts(with: crlf) {
                    guard afterZero.count == 2 else { throw InboxError.invalid }
                    rawChunked.removeAll()
                    return true
                }
                // Optional trailer headers terminated by \r\n\r\n
                if let trailerEnd = afterZero.range(of: Data("\r\n\r\n".utf8)) {
                    guard trailerEnd.upperBound == afterZero.endIndex else { throw InboxError.invalid }
                    rawChunked.removeAll()
                    return true
                }
                guard afterZero.count <= 4096 else { throw InboxError.invalid }
                return false
            }
            guard data.count + chunkSize <= DesktopBatch.requestLimit else { throw BridgeError.batchLimit }
            let bodyStart = lineEnd.upperBound
            let bodyEnd = bodyStart + chunkSize
            let chunkEnd = bodyEnd + 2
            guard rawChunked.endIndex >= chunkEnd else { return false }
            guard rawChunked[bodyEnd..<chunkEnd] == crlf else { throw InboxError.invalid }
            data.append(rawChunked[bodyStart..<bodyEnd])
            rawChunked = Data(rawChunked[chunkEnd...])
        }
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
    var contentType: String?
    var sessionID: String?
    /// The request named an MCP session this hub does not know (it restarted): the relay re-introduces its client.
    var forgottenSession = false

    static func json(_ value: JSONObject, _ status: Int = 200) throws -> Self {
        try Self(status: status, body: JSONSerialization.data(withJSONObject: value, options: .withoutEscapingSlashes))
    }

    static func png(_ data: Data) -> Self {
        Self(status: 200, body: data, contentType: "image/png")
    }

    static func error(_ status: Int) -> Self {
        let message = status == 429 ? "rate_limited" : HTTPURLResponse.localizedString(forStatusCode: status)
        return (try? json(["ok": false, "error": message], status)) ?? Self(status: status)
    }

    /// The status line and headers. A stream has no length: it ends when the connection closes.
    func head(origin: String?, length: Int?) -> String {
        let mime = contentType ?? "\(html ? "text/html" : "application/json"); charset=utf-8"
        var lines = ["HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))"]
        if let length { lines.append("Content-Length: \(length)") }
        lines += ["Connection: close", "Cache-Control: no-store",
                  "Content-Type: \(mime)",
                  "Referrer-Policy: no-referrer", "X-Frame-Options: DENY", "X-Content-Type-Options: nosniff"]
        if let sessionID { lines.append("Mcp-Session-Id: \(sessionID)") }
        if forgottenSession { lines.append("Foveo-Session: unknown") }
        if html { lines.append("Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'") }
        if let origin {
            lines += ["Access-Control-Allow-Origin: \(origin)", "Vary: Origin",
                      "Access-Control-Allow-Methods: GET, POST, DELETE, OPTIONS",
                      "Access-Control-Allow-Headers: Content-Type, X-Foveo-Token, X-Pin-Token, Authorization, Mcp-Session-Id, MCP-Protocol-Version, Last-Event-ID"]
        }
        return lines.joined(separator: "\r\n") + "\r\n\r\n"
    }

    func bytes(origin: String?) -> Data { Data(head(origin: origin, length: body.count).utf8) + body }
}
