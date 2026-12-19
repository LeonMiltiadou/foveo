import Foundation

/// One MCP client the hub has actually heard from: its `initialize`, and what its last `tools/list` held.
struct MCPClientSession: Equatable, Sendable {
    let id: String
    /// `clientInfo.name`, as the client sent it.
    let name: String
    var version = ""
    var lastSeen = Date()
    /// Whether the client's latest `tools/list` held the `hands_*` tools. Nil until it has listed.
    var handsVisible: Bool?

    /// The agent's name as Foveo shows it ("Claude Code", "Cursor"), or the client's own name.
    var agent: String { AgentConnector.displayName(name) }
}

final class HubRoutes {
    let base: URL
    let store: LocalInboxStore
    private let token: String
    private let devices: HubDevices
    private let handsTokens: HandsTokens
    private var pairing = HubPairing()
    /// Serves `/v1/hands/*` once Hands runs in Swift. Set by the hub, read only on the hub queue.
    var provider: HubRouteProvider?
    // Accessed only on the hub queue. Never infer a reader from the most recent handshake.
    private var sessions: [String: MCPClientSession] = [:]
    /// Open `GET /mcp` event streams, by session: where `notifications/tools/list_changed` goes. Each keeps
    /// a check of the token it was opened with, so a revoked device stops hearing anything.
    private var streams: [String: (stream: HubEventStream, valid: () -> Bool)] = [:]
    /// MCP streams are capped below the hub's long-lived budget, so agents never crowd out Hands polls.
    static let maxMCPStreams = 6

    // Keep initialized HTTP MCP sessions registered for the lifetime of the local hub;
    // direct HTTP clients stay idle without periodic pings.
    private var clients: [JSONObject] {
        Dictionary(grouping: sessions.values, by: \.name).map { name, visits in
            ["name": name, "lastSeenAt": visits.map(\.lastSeen).max()!.ISO8601Format()]
        }.sorted { $0.string("name") < $1.string("name") }
    }

    /// Every live MCP session, from real `initialize` and `tools/list` handshakes. Hub queue only.
    var mcpSessions: [MCPClientSession] { sessions.values.sorted { $0.lastSeen > $1.lastSeen } }

    /// Tells every client holding a `GET /mcp` stream that its tool list changed. Hub queue only.
    func notifyToolsChanged() {
        let note = #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#
        for (id, entry) in streams {
            guard entry.valid() else { entry.stream.close(); streams[id] = nil; continue }
            if !entry.stream.send(event: "message", data: note) { streams[id] = nil }
        }
    }

    init(port: UInt16, store: LocalInboxStore, token: String) {
        base = URL(string: "http://127.0.0.1:\(port)")!
        self.store = store
        self.token = token
        devices = HubDevices(store: store)
        handsTokens = HandsTokens(policy: HandsPolicyStore(directory: store.directory), store: store)
    }

    /// Settles who is calling. The master token is admin, a device token is whatever that device was issued.
    private func principal(for provided: String) throws -> HubPrincipal? {
        if HubIdentity.matches(provided, token) { return .admin }
        if provided.hasPrefix("fvh_") {
            // Scoped Hands tokens from `foveo hands token create`: Hands scopes only, never Eyes.
            return try handsTokens.authenticate(provided).map { HubPrincipal(kind: .device, id: $0.id, scopes: $0.scopes) }
        }
        return devices.authenticate(provided)
    }

    /// A paired device gets its own token, never the master one, and only the scopes pairing grants.
    private func pairedToken(origin: String?, link: [String: String]? = nil) throws -> String {
        let browser = origin?.hasPrefix("chrome-extension://") == true || origin?.hasPrefix("moz-extension://") == true
        return try devices.issue(label: browser ? "Browser extension" : "Paired device",
                                 scopes: HubDevices.pairingScopes, browser: browser ? link : nil).token
    }

    private enum Admission {
        case answered(HubResponse)
        case authorized(HubPrincipal)
    }

    func respond(to request: HubRequest) throws -> HubOutcome {
        switch try admit(request) {
        case .answered(let response):
            return .response(response)
        case .authorized(let principal):
            if HandsOrigin.isHandsPath(request.url.path) {
                guard let provider else { return .response(.error(404)) }
                return try provider.respond(to: request, principal: principal)
            }
            if request.method == "POST", request.url.path == "/mcp" {
                // Any call counts as activity, Hands calls included, before either side answers it.
                if let id = request.headers["mcp-session-id"], sessions[id] != nil { sessions[id]?.lastSeen = Date() }
                if let provider, let message = try? request.json(), let outcome = provider.mcp(message, principal: principal,
                                                                                              agent: request.headers["mcp-session-id"].flatMap { sessions[$0]?.name }) {
                    // A Hands answer tells the relay it was forgotten too, so it introduces its client again. A
                    // parked answer doesn't: the relay's next request carries the news.
                    guard case .response(var response) = outcome else { return outcome }
                    response.forgottenSession = forgotten(request, message)
                    return .response(response)
                }
            }
            if request.method == "GET", request.url.path == "/mcp" { return mcpStream(request) }
            return .response(try respondToEyes(request, principal: principal))
        }
    }

    /// The caller names a session this hub doesn't know: it began before the hub last started.
    private func forgotten(_ request: HubRequest, _ message: JSONObject) -> Bool {
        let id = request.headers["mcp-session-id"] ?? ""
        return !id.isEmpty && sessions[id] == nil && message.string("method") != "initialize"
    }

    /// Host, origin, pairing, then token and scope. Nothing past this point runs for a caller who fails here.
    private func admit(_ request: HubRequest) throws -> Admission {
        let path = request.url.path
        let method = request.method
        let hosts = [base.host!, "localhost"].map { "\($0):\(base.port!)" }
        guard let host = request.headers["host"], hosts.contains(host.lowercased()) else { return .answered(.error(403)) }
        let origin = request.headers["origin"]
        let hands = HandsOrigin.isHandsPath(path)
        // Hands refusals carry the same codes the Node hub gives, so a driver cannot tell the hubs apart.
        func refuse(_ status: Int, _ code: String, _ message: String? = nil, _ extra: JSONObject = [:]) -> Admission {
            .answered(hands ? HandsHub.response(HandsError(status, code, message, extra: extra)) : .error(status))
        }
        if let origin {
            if hands {
                // Browsers never reach the driver routes. The executor channel takes exactly the pinned extension.
                let pinned = HandsOrigin.pinnedExtensionID(in: store.directory)
                guard HandsOrigin.allows(origin: origin, path: path, pinnedExtensionID: pinned) else {
                    return refuse(403, "origin_refused")
                }
            } else {
                let local = hosts.contains { "http://" + $0 == origin }
                let browser = origin.range(of: #"^(chrome|moz)-extension://[a-zA-Z0-9-]+$"#, options: .regularExpression) != nil
                let mcp = path == "/mcp" && (try? BridgeClient.endpoint(origin)).map(BridgeClient.local) == true
                guard browser || mcp || (local && ["/pair", "/pair/redeem"].contains(path)) else { return .answered(.error(403)) }
            }
            request.allowedOrigin = origin
        }
        if method == "OPTIONS" { return .answered(HubResponse(status: 204)) }
        if method == "POST", path == HandsOrigin.enrollPath,
           ["authorization", "x-foveo-token", "x-pin-token"].allSatisfy({ request.headers[$0] == nil }) {
            // Foveo for Mac's Connect button: a single-use link minted here stands in for the admin token, so
            // Chrome gets only its executor token and Eyes stays paired wherever it is. This machine only.
            guard !HandsHub.forwardHeaders.contains(where: { request.headers[$0] != nil }) else {
                return refuse(403, "remote_refused", "Connect links work only on this computer.")
            }
            guard HandsOrigin.extensionID(origin: origin) != nil else {
                return refuse(403, "origin_refused", "Only Foveo for Chrome can turn Hands on this way.")
            }
            guard let body = try? request.json(), body.count == 1, let nonce = body["nonce"] as? String else {
                return refuse(400, "invalid_request", #"Send {"nonce": "<link code>"}."#)
            }
            guard pairing.consumeHandsNonce(nonce) else {
                return refuse(401, "link_expired", "This Connect link expired or was already used. Click Connect in Foveo again.")
            }
            return .authorized(.connectLink)
        }
        var query = JSONObject()
        for item in request.url.queryItems ?? [] { query[item.name] = item.value ?? "" }
        switch (method, path) {
        case ("GET", "/identify"):
            let challenge = query.string("challenge")
            guard challenge.range(of: "^[a-fA-F0-9]{16,128}$", options: .regularExpression) != nil else { return .answered(.error(400)) }
            return .answered(try .json(["ok": true, "service": "foveo", "proof": HubIdentity.proof(token, challenge: challenge)]))
        case ("GET", "/pair"):
            return .answered(HubResponse(status: 200, body: try InboxResources.pairingPage(base), html: true))
        case ("POST", "/pair/redeem"):
            let body = try request.json()
            guard body.count == 1 else { return .answered(.error(400)) }
            let link: [String: String]?
            if let nonce = body["nonce"] as? String {
                link = pairing.browserLinks[nonce]
                guard origin != nil else { return .answered(.error(403)) }
                guard pairing.consumeNonce(nonce) else {
                    return .answered(try .json(["ok": false, "error": "Pairing link expired"], 401))
                }
            } else if let code = body["code"] as? String {
                let status = pairing.consumeCode(code)
                guard status == 200 else { return .answered(try .json(["error": status == 429 ? "rate_limited" : "invalid"], status)) }
                return .answered(try .json(["ok": true, "token": try pairedToken(origin: origin)]))
            } else { return .answered(.error(400)) }
            return .answered(try .json(["ok": true, "token": try pairedToken(origin: origin, link: link), "bridgeUrl": base.absoluteString]))
        default: break
        }

        let auth = request.headers["authorization"] ?? ""
        let bearer = auth.lowercased().hasPrefix("bearer ") ? String(auth.dropFirst(7)) : ""
        let legacy = path == "/mcp" ? nil : request.headers["x-pin-token"]
        let provided = request.headers["x-foveo-token"] ?? legacy ?? bearer
        request.credential = provided
        let found: HubPrincipal?
        do { found = try principal(for: provided) } catch let error as HandsError { return .answered(HandsHub.response(error)) }
        guard let caller = found else { return refuse(401, "unauthorized", "Send Authorization: Bearer <token>.") }
        let requirement = HubAccess.requirement(method: method, path: path)
        guard caller.permits(requirement) else {
            let need: [String]
            if case .anyOf(let scopes) = requirement { need = scopes.map(\.rawValue) } else { need = ["admin"] }
            return refuse(403, "scope", "This token lacks \(need.joined(separator: " or ")).", ["need": need])
        }
        // A stream outlives this request: it re-checks the token on every keepalive.
        // Safe from any queue: the master token and Hands tokens are checked without the device cache.
        let master = token, tokens = handsTokens
        request.revalidate = {
            if caller.kind == .admin { return HubIdentity.matches(provided, master) }
            if provided.hasPrefix("fvh_") { return (try? tokens.authenticate(provided))??.id == caller.id }
            return true
        }
        return .authorized(path == "/mcp" ? caller.forMCPSession : caller)
    }

    /// The optional Streamable HTTP event stream. Only a known session gets one; anything else is told
    /// the stream is not offered (405), which every client tolerates.
    private func mcpStream(_ request: HubRequest) -> HubOutcome {
        let id = request.headers["mcp-session-id"] ?? ""
        guard sessions[id] != nil, request.headers["accept"]?.contains("text/event-stream") == true else {
            return .response(.error(405))
        }
        let provided = request.credential ?? ""
        let valid: () -> Bool = { [weak self] in ((try? self?.principal(for: provided)) ?? nil) != nil }
        return .stream { [weak self] stream in self?.attach(stream, session: id, valid: valid) }
    }

    private func attach(_ stream: HubEventStream, session id: String, valid: @escaping () -> Bool) {
        guard sessions[id] != nil else { return stream.close() }
        streams.removeValue(forKey: id)?.stream.close()
        if streams.count >= Self.maxMCPStreams,
           let oldest = streams.keys.min(by: { (sessions[$0]?.lastSeen ?? .distantPast) < (sessions[$1]?.lastSeen ?? .distantPast) }) {
            streams.removeValue(forKey: oldest)?.stream.close()
        }
        streams[id] = (stream, valid)
        stream.comment("connected")
        stream.onEnd = { [weak self, weak stream] _ in
            guard let self, let stream, self.streams[id]?.stream === stream else { return }
            self.streams[id] = nil
        }
    }

    private static func clean(_ value: String) -> String {
        let trimmed = String(value.prefix(80))
        return trimmed.rangeOfCharacter(from: .controlCharacters) == nil ? trimmed : ""
    }

    private func respondToEyes(_ request: HubRequest, principal: HubPrincipal) throws -> HubResponse {
        let path = request.url.path
        let method = request.method
        var query = JSONObject()
        for item in request.url.queryItems ?? [] { query[item.name] = item.value ?? "" }
        switch (method, path) {
        case ("GET", "/health"):
            return try .json(["ok": true, "service": "foveo", "version": "0.1.2", "targetsEnabled": false,
                              "connectedClients": clients])
        case ("GET", "/batches"):
            var limit = 50
            if let rawLimit = query["limit"] as? String {
                guard let parsed = Int(rawLimit), parsed >= 1 else { return .error(400) }
                limit = min(parsed, 100)
            }
            return try .json(["ok": true, "batches": store.read().summaries(limit: limit)])
        case ("GET", "/batches/thumbnail"):
            let batchId = LocalInboxStore.Snapshot.batch(query.string("batchId"))
            guard !batchId.isEmpty else { return .error(400) }
            guard let png = try store.thumbnailData(for: batchId) else { return .error(404) }
            return .png(png)
        case ("POST", "/batches/resolve"):
            let body = try request.json()
            guard let rawId = body["batchId"] as? String else { return .error(400) }
            let batchId = LocalInboxStore.Snapshot.batch(rawId)
            guard !batchId.isEmpty else { return .error(400) }
            guard let reply = try store.resolveBatch(batchId) else { return .error(404) }
            return try .json(reply)
        case ("POST", "/batches/reopen"):
            let body = try request.json()
            guard let rawId = body["batchId"] as? String else { return .error(400) }
            let batchId = LocalInboxStore.Snapshot.batch(rawId)
            guard !batchId.isEmpty else { return .error(400) }
            guard let reply = try store.reopenBatch(batchId) else { return .error(404) }
            return try .json(reply)
        case ("POST", "/batches/clear-resolved"):
            _ = try request.json()
            return try .json(store.clearResolved())
        case ("GET", "/targets"): return try .json(["enabled": false, "targets": []])
        case ("GET", "/devices"):
            return try .json(["ok": true, "devices": devices.list()])
        case ("DELETE", _) where path.hasPrefix("/devices/"):
            guard try devices.revoke(String(path.dropFirst("/devices/".count))) else { return .error(404) }
            return try .json(["ok": true])
        case ("POST", "/pair/status"):
            let id = try request.json().string("browserReceipt")
            guard UUID(uuidString: id) != nil else { return .error(400) }
            var status: JSONObject
            if pairing.pendingBrowser(owner: principal.id, receipt: id) {
                status = ["state": "pending"]
            } else {
                status = try devices.browserStatus(owner: principal.id, receipt: id)
            }
            status["ok"] = true
            return try .json(status)
        case ("POST", "/pair/create"):
            let body = (try? request.json()) ?? [:]
            if let mode = body["mode"] {
                guard mode as? String == "hands" else { return try .json(["ok": false, "error": "Expected mode \"hands\" or no mode"], 400) }
                // A Connect link for Foveo for Chrome's Hands. Only the person's own admin token, asking from this
                // machine, may make one, and the link always names this machine's loopback address.
                guard principal.kind == .admin, !HandsHub.forwardHeaders.contains(where: { request.headers[$0] != nil }) else {
                    return try .json(["ok": false, "error": "Hands links are made only on this computer."], 403)
                }
                let nonce = try pairing.createHandsNonce()
                return try .json(["ok": true, "mode": "hands", "nonce": nonce, "pairUrl": "\(base)/pair?mode=hands#\(nonce)",
                                  "expiresInMs": HubPairing.nonceTTLMs], 201)
            }
            let nonce = try pairing.createNonce(browserOwner: body["browser"] as? Bool == true ? principal.id : nil)
            var response: JSONObject = ["ok": true, "nonce": nonce, "pairUrl": "\(base)/pair#\(nonce)",
                                        "expiresInMs": HubPairing.nonceTTLMs]
            response["browserReceipt"] = pairing.browserLinks[nonce]?["receipt"]
            return try .json(response, 201)
        case ("POST", "/pair/code"):
            let body = try request.json()
            guard body["ttlMs"] == nil || body["ttlMs"] is Int else { return .error(400) }
            return try .json(pairing.createCode(ttl: body["ttlMs"] as? Int ?? 300000))
        case ("POST", "/captures"), ("POST", "/pins"):
            let body = try request.json()
            let submission = try store.submit(body)
            if principal.kind == .device, body.string("source") == "browser",
               let origin = request.allowedOrigin, origin.hasPrefix("chrome-extension://") || origin.hasPrefix("moz-extension://") {
                // Receipt storage must never turn a completed send into a retry.
                try? devices.browserReceived(principal.id, batch: submission.string("batchId"))
            }
            return try .json(submission, 201)
        case ("GET", "/pins"):
            let snapshot = try store.read()
            if !["all", "open", "resolved"].contains(query.string("status")) { query["status"] = "all" }
            let view = snapshot.matching(query)
            return try .json(["ok": true, "pins": view.pins, "batches": view.batches, "openBatches": snapshot.openBatches])
        case ("POST", "/pins/resolve"), ("DELETE", "/pins"):
            var reply = try method == "DELETE" ? store.clear(query) : store.resolve(request.json())
            reply["ok"] = true
            return try .json(reply)
        case ("POST", "/mcp"):
            let message = try request.json()
            let id = request.headers["mcp-session-id"] ?? ""
            var mcp = InboxMCP(store: store, reader: sessions[id]?.name ?? "AI") { [self] in
                let nonce = try pairing.createNonce()
                return ("\(base)/pair#\(nonce)", HubPairing.nonceTTLMs)
            }
            mcp.extraTools = provider?.mcpTools(for: principal) ?? []
            guard let reply = mcp.handle(message) else { return HubResponse(status: 202) }
            var response = try HubResponse.json(reply)
            response.forgottenSession = forgotten(request, message)
            if message.string("method") == "tools/list",
               let result = reply["result"] as? JSONObject, let tools = result["tools"] as? [JSONObject] {
                // What this client now believes it can call: Hands tools, or not.
                let hands = tools.contains { $0.string("name").hasPrefix("hands_") }
                if sessions[id] != nil { sessions[id]?.handsVisible = hands }
                // Only a caller allowed Hands at all tells us whether Hands was showing.
                if principal.scopes.contains(.handsRead) || principal.scopes.contains(.handsRun) {
                    provider?.servedTools(handsVisible: hands)
                }
            }
            if message.string("method") == "initialize", reply["result"] != nil,
               let params = message["params"] as? JSONObject, let info = params["clientInfo"] as? JSONObject {
                let name = Self.clean(info.trimmed("name"))
                if !name.isEmpty {
                    if sessions.count >= 128, let oldest = sessions.min(by: { $0.value.lastSeen < $1.value.lastSeen }) {
                        sessions[oldest.key] = nil
                        streams.removeValue(forKey: oldest.key)?.stream.close()
                    }
                    let key = UUID().uuidString
                    sessions[key] = MCPClientSession(id: key, name: name, version: Self.clean(info.trimmed("version")))
                    response.sessionID = key
                }
            }
            return response
        case ("DELETE", "/mcp"):
            if let id = request.headers["mcp-session-id"] {
                sessions[id] = nil
                streams.removeValue(forKey: id)?.stream.close()
            }
            return HubResponse(status: 204)
        case (_, "/mcp"): return .error(405)
        default: return .error(404)
        }
    }
}

struct HubPairing {
    static let nonceTTLSeconds: TimeInterval = 300
    static let nonceTTLMs = 300_000

    private var nonces = [String: Date]()
    /// Connect links for Foveo for Chrome's Hands: a pool of their own, so they never pair Eyes and Eyes links never enroll Hands.
    private var handsNonces = [String: Date]()
    private var codes = [String: Date]()
    private var failures = [Date]()

    private static func prune(_ pending: inout [String: Date], now: Date) {
        pending = pending.filter { $0.value > now }
        if pending.count >= 32, let oldest = pending.min(by: { $0.value < $1.value }) { pending[oldest.key] = nil }
    }

    private(set) var browserLinks = [String: [String: String]]()

    func pendingBrowser(owner: String, receipt: String) -> Bool {
        browserLinks.contains { key, link in
            link["owner"] == owner && link["receipt"] == receipt && (nonces[key] ?? .distantPast) > Date()
        }
    }

    mutating func createNonce(now: Date = Date(), browserOwner: String? = nil) throws -> String {
        Self.prune(&nonces, now: now)
        browserLinks = browserLinks.filter { nonces[$0.key] != nil }
        let nonce = try randomHex(16)
        if let browserOwner {
            browserLinks[nonce] = ["owner": browserOwner, "receipt": UUID().uuidString.lowercased()]
        }
        nonces[nonce] = now.addingTimeInterval(Self.nonceTTLSeconds)
        return nonce
    }

    mutating func consumeNonce(_ nonce: String, now: Date = Date()) -> Bool {
        browserLinks[nonce] = nil
        guard let expiry = nonces.removeValue(forKey: nonce) else { return false }
        return now < expiry
    }

    mutating func createHandsNonce(now: Date = Date()) throws -> String {
        Self.prune(&handsNonces, now: now)
        let nonce = try randomHex(16)
        handsNonces[nonce] = now.addingTimeInterval(Self.nonceTTLSeconds)
        return nonce
    }

    /// Single use: the first attempt spends the link, whatever the outcome.
    mutating func consumeHandsNonce(_ nonce: String, now: Date = Date()) -> Bool {
        guard let expiry = handsNonces.removeValue(forKey: nonce) else { return false }
        return now < expiry
    }

    mutating func createCode(ttl: Int = 300000, now: Date = Date()) -> JSONObject {
        Self.prune(&codes, now: now)
        let duration = min(600000, max(30000, ttl))
        let expiry = now.addingTimeInterval(Double(duration) / 1000)
        var code: String
        repeat {
            code = String((0..<6).map { _ in PairLink.alphabet.randomElement()! })
        } while codes[code] != nil
        codes[code] = expiry
        return ["ok": true, "code": String(code.prefix(3)) + "-" + code.suffix(3),
                "expiresAt": Int(expiry.timeIntervalSince1970 * 1000), "expiresInMs": duration]
    }

    mutating func consumeCode(_ input: String, now: Date = Date()) -> Int {
        failures.removeAll { now.timeIntervalSince($0) >= 300 }
        guard failures.count < 5 else { return 429 }
        guard let code = PairLink.normalized(input), let expiry = codes.removeValue(forKey: code), expiry > now else {
            failures.append(now)
            return failures.count >= 5 ? 429 : 401
        }
        return 200
    }
}
