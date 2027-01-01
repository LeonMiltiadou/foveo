import Foundation
import Security
import FoveoTransport

typealias BridgeClient = FoveoTransport.BridgeClient
typealias BridgeError = FoveoTransport.BridgeError
typealias HubIdentity = FoveoTransport.HubIdentity
typealias HandsToolsWatch = FoveoTransport.HandsToolsWatch

/// A manual pairing belongs to one endpoint. Changing the URL cannot forward another bridge's token.
enum BridgeSettings {
    static let defaultURL = "http://127.0.0.1:47832"
    static let urlKey = "bridgeURL"
    static var address: String { UserDefaults.standard.string(forKey: urlKey) ?? defaultURL }

    private static func query(_ url: URL) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: AppIdentity.current.keychainService,
         kSecAttrAccount as String: url.absoluteString]
    }

    static func manualToken(for url: URL) throws -> String {
        var request = query(url)
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else { throw BridgeError.keychain }
        return value
    }

    static func save(url: URL, token: String) throws {
        let request = query(url) as CFDictionary
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            let status = SecItemDelete(request)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw BridgeError.keychain }
        } else {
            let data = [kSecValueData as String: Data(value.utf8)]
            let status = SecItemUpdate(request, data as CFDictionary)
            if status == errSecItemNotFound {
                var item = query(url)
                item[kSecValueData as String] = Data(value.utf8)
                item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw BridgeError.keychain }
            } else if status != errSecSuccess { throw BridgeError.keychain }
        }
        UserDefaults.standard.set(url.absoluteString, forKey: urlKey)
        NotificationCenter.default.post(name: .bridgePaired, object: nil)
    }

    static func removePairings() {
        let request: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                      kSecAttrService as String: AppIdentity.current.keychainService]
        SecItemDelete(request as CFDictionary)
    }

    static func client() throws -> BridgeClient {
        let url = try BridgeClient.endpoint(address)
        return try BridgeClient(url: url, manualToken: address == defaultURL ? "" : manualToken(for: url))
    }
}

struct BridgeTarget: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
}

struct BridgeReceipt: Decodable, Equatable {
    let batchId: String
    let prompt: String
    let dispatched: Bool?
    let targetName: String?
    /// The place's own words when it refused, such as a project that is gone.
    let dispatchReason: String?

    /// Without a place to go, the Inbox is where it was meant to arrive.
    func arrived(at target: BridgeTarget?) -> Bool { target == nil || dispatched == true }
}

struct HubHealth: Sendable, Equatable {
    let version: String?
    let clients: [String]
    let handsEnabled: Bool?
    let handsBrowserConnected: Bool?
}

extension BridgeClient {
    private func fetch<T: Decodable>(_ path: String, query: [URLQueryItem] = [], body: Data? = nil,
                                     missing: T? = nil, timeout: TimeInterval? = nil) async throws -> T {
        let result: (Data, URLResponse)
        var call = request(path, query: query, body: body)
        if let timeout { call.timeoutInterval = timeout }
        do { result = try await Self.session.data(for: call) }
        catch { throw BridgeError.unreachable }
        switch (result.1 as? HTTPURLResponse)?.statusCode {
        case 200, 201:
            guard let value = try? JSONDecoder().decode(T.self, from: result.0) else { throw BridgeError.rejected }
            return value
        case 404:
            if let missing { return missing }
            throw BridgeError.rejected
        case 413: throw BridgeError.batchLimit
        case 401, 403: throw BridgeError.unauthorized
        default: throw BridgeError.rejected
        }
    }

    private func postAck(_ path: String, body: Data) async throws {
        if isDefaultInbox { try await verifyLocalBridge() }
        let result: (Data, URLResponse)
        do { result = try await Self.session.data(for: request(path, body: body)) }
        catch { throw BridgeError.unreachable }
        switch (result.1 as? HTTPURLResponse)?.statusCode {
        case 200, 201, 204:
            return
        case 401, 403:
            throw BridgeError.unauthorized
        default:
            throw BridgeError.rejected
        }
    }

    func targets() async throws -> [BridgeTarget] { try await targetList().targets }

    /// `error` is set when the Hub answered but couldn't read the list, so an empty one proves nothing.
    func targetList() async throws -> (targets: [BridgeTarget], error: String?) {
        struct List: Decodable { let enabled: Bool; let targets: [BridgeTarget]; let error: String? }
        let started = CFAbsoluteTimeGetCurrent()
        let host = DiagnosticFileLogger.safeHost(from: base) ?? "unknown"
        do {
            let list: List = try await fetch("targets")
            let result = list.enabled ? list.targets : []
            DiagnosticLog.info("bridge", list.error == nil ? "targets.ok" : "targets.unread", [
                "host": .string(host),
                "enabled": .bool(list.enabled),
                "count": .int(result.count),
                "ms": .int(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)),
            ])
            return (result, list.error)
        } catch {
            DiagnosticLog.warn("bridge", "targets.failed", [
                "host": .string(host),
                "reason": .string(String(describing: error)),
                "ms": .int(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)),
            ])
            throw error
        }
    }

    var inboxLocation: String {
        Self.local(base) ? "this Mac" : (base.host ?? "the remote machine")
    }

    func checkHealth() async throws { _ = try await health() }

    func connectedClients() async throws -> [String] { try await health().clients }

    func health() async throws -> HubHealth {
        struct Health: Decodable {
            struct Client: Decodable {
                let name: String
                enum Fields: String, CodingKey { case name }
                init(from decoder: Decoder) throws {
                    if let text = try? decoder.singleValueContainer().decode(String.self) { name = text }
                    else { name = try decoder.container(keyedBy: Fields.self).decode(String.self, forKey: .name) }
                }
            }
            let ok: Bool
            let service: String
            let version: String?
            let connectedClients: [Client]?
            let handsEnabled: Bool?
            let handsBrowserConnected: Bool?
        }
        let started = CFAbsoluteTimeGetCurrent()
        let host = DiagnosticFileLogger.safeHost(from: base) ?? "unknown"
        do {
            let health: Health = try await fetch("health")
            guard health.ok, health.service == "foveo" else { throw BridgeError.rejected }
            let version = health.version?.trimmingCharacters(in: .whitespacesAndNewlines)
            let clients = health.connectedClients?.map(\.name) ?? []
            var fields: [String: DiagnosticValue] = [
                "host": .string(host),
                "clientCount": .int(clients.count),
                "ms": .int(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)),
            ]
            if let version, !version.isEmpty { fields["hubVersion"] = .string(version) }
            if let handsEnabled = health.handsEnabled { fields["handsEnabled"] = .bool(handsEnabled) }
            DiagnosticLog.debug("bridge", "health.ok", fields)
            return HubHealth(
                version: version,
                clients: clients,
                handsEnabled: health.handsEnabled,
                handsBrowserConnected: health.handsBrowserConnected
            )
        } catch {
            DiagnosticLog.warn("bridge", "health.failed", [
                "host": .string(host),
                "reason": .string(String(describing: error)),
                "ms": .int(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)),
            ])
            throw error
        }
    }

    func batches() async throws -> [BatchSummary] {
        struct List: Decodable { let batches: [BatchSummary] }
        let result: List = try await fetch("batches", missing: List(batches: []))
        return result.batches
    }

    func thumbnailData(for batchId: String) async throws -> Data {
        if isDefaultInbox { try await verifyLocalBridge() }
        let trimmed = batchId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw BridgeError.rejected }
        var req = request("batches/thumbnail", query: [URLQueryItem(name: "batchId", value: trimmed)])
        req.timeoutInterval = 15
        let result: (Data, URLResponse)
        do { result = try await Self.session.data(for: req) }
        catch { throw BridgeError.unreachable }
        switch (result.1 as? HTTPURLResponse)?.statusCode {
        case 200:
            guard !result.0.isEmpty else { throw BridgeError.rejected }
            return result.0
        case 401, 403:
            throw BridgeError.unauthorized
        default:
            throw BridgeError.rejected
        }
    }

    func resolveBatch(_ batchId: String) async throws {
        let trimmed = batchId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw BridgeError.rejected }
        let body = try JSONEncoder().encode(["batchId": trimmed])
        try await postAck("batches/resolve", body: body)
    }

    func reopenBatch(_ batchId: String) async throws {
        let trimmed = batchId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw BridgeError.rejected }
        let body = try JSONEncoder().encode(["batchId": trimmed])
        try await postAck("batches/reopen", body: body)
    }

    func clearResolvedBatches() async throws {
        try await postAck("batches/clear-resolved", body: Data("{}".utf8))
    }

    func connectedTargets() async throws -> [BridgeTarget] {
        try await checkHealth()
        return try await targets()
    }

    var isLocalInbox: Bool { Self.local(base) }
    var isDefaultInbox: Bool { base.absoluteString == BridgeSettings.defaultURL }

    func send(_ batch: DesktopBatch) async throws -> BridgeReceipt {
        let started = CFAbsoluteTimeGetCurrent()
        let host = DiagnosticFileLogger.safeHost(from: base) ?? "unknown"
        do {
            if isDefaultInbox { try await verifyLocalBridge() }
            let receipt: BridgeReceipt = try await fetch("captures", body: batch.encoded())
            guard !receipt.prompt.isEmpty, !receipt.batchId.isEmpty else { throw BridgeError.rejected }
            var fields: [String: DiagnosticValue] = [
                "host": .string(host),
                "batchId": .string(receipt.batchId),
                "ms": .int(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)),
            ]
            if let dispatched = receipt.dispatched { fields["dispatched"] = .bool(dispatched) }
            DiagnosticLog.info("capture", "send.ok", fields)
            return receipt
        } catch {
            DiagnosticLog.warn("capture", "send.failed", [
                "host": .string(host),
                "reason": .string(String(describing: error)),
                "ms": .int(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)),
            ])
            throw error
        }
    }
}

struct PairLink {
    static let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    let url: URL
    let code: String

    static func normalized(_ input: String) -> String? {
        guard input.utf8.count <= 24, input.allSatisfy(\.isASCII) else { return nil }
        let code = input.uppercased().filter { $0 != "-" && $0 != " " }
        return code.count == 6 && code.allSatisfy(alphabet.contains) ? code : nil
    }

    init(url: URL, code: String) throws {
        self.url = try BridgeClient.endpoint(url.absoluteString)
        guard url.scheme == "https" || ["127.0.0.1", "localhost"].contains(url.host?.lowercased()),
              let code = Self.normalized(code) else { throw PairError.invalid }
        self.code = code
    }

    init(_ link: URL) throws {
        guard let parts = URLComponents(url: link, resolvingAgainstBaseURL: false),
              parts.scheme == "foveo", parts.host == "pair", parts.user == nil, parts.password == nil,
              parts.port == nil, parts.path.isEmpty, parts.fragment == nil,
              let items = parts.queryItems, items.count == 2,
              let address = items.first(where: { $0.name == "url" })?.value,
              let code = items.first(where: { $0.name == "code" })?.value else { throw PairError.invalid }
        try self.init(url: BridgeClient.endpoint(address), code: code)
    }

    func redeem() async throws -> String {
        let started = CFAbsoluteTimeGetCurrent()
        let host = DiagnosticFileLogger.safeHost(from: url) ?? "unknown"
        var request = URLRequest(url: url.appendingPathComponent("pair/redeem"), timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["code": code])
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await BridgeClient.session.data(for: request)
        } catch {
            DiagnosticLog.warn("pairing", "code.redeemed", [
                "host": .string(host),
                "ok": .bool(false),
                "reason": .string("network_error"),
                "ms": .int(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)),
            ])
            throw error
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let ms = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
        switch status {
        case 429:
            DiagnosticLog.warn("pairing", "code.redeemed", ["host": .string(host), "ok": .bool(false), "status": .int(status), "reason": .string("rate_limited"), "ms": .int(ms)])
            throw PairError.limited
        case 401:
            DiagnosticLog.warn("pairing", "code.redeemed", ["host": .string(host), "ok": .bool(false), "status": .int(status), "reason": .string("expired"), "ms": .int(ms)])
            throw PairError.expired
        case 200:
            struct Result: Decodable { let ok: Bool; let token: String }
            guard let result = try? JSONDecoder().decode(Result.self, from: data), result.ok,
                  result.token.count >= 16, result.token.rangeOfCharacter(from: .controlCharacters) == nil
            else {
                DiagnosticLog.warn("pairing", "code.redeemed", ["host": .string(host), "ok": .bool(false), "status": .int(status), "reason": .string("invalid_payload"), "ms": .int(ms)])
                throw BridgeError.rejected
            }
            DiagnosticLog.info("pairing", "code.redeemed", ["host": .string(host), "ok": .bool(true), "ms": .int(ms)])
            return result.token
        default:
            DiagnosticLog.warn("pairing", "code.redeemed", ["host": .string(host), "ok": .bool(false), "status": .int(status), "reason": .string("rejected"), "ms": .int(ms)])
            throw BridgeError.rejected
        }
    }

    func connect(save: (URL, String) throws -> Void) async throws -> Int {
        let token = try await redeem()
        let count = try await BridgeClient(url: url, manualToken: token).connectedTargets().count
        try Task.checkCancellation()
        try save(url, token)
        return count
    }

    enum PairError: LocalizedError {
        case invalid, limited, expired
        var errorDescription: String? {
            switch self {
            case .invalid: "Check the machine address and six-character pairing code."
            case .limited: "Too many attempts. Wait five minutes and request a new code."
            case .expired: "That code is invalid or expired. Request a new code."
            }
        }
    }
}

extension BridgeClient {
    func browserPairURL() async throws -> URL { try await browserLink().url }

    func browserLink() async throws -> (url: URL, receipt: String?) {
        if Self.local(base) { try await verifyLocalBridge() }
        struct Pair: Decodable { let nonce: String; let browserReceipt: String? }
        let pair: Pair = try await fetch("pair/create", body: Data(#"{"browser":true}"#.utf8))
        guard pair.nonce.range(of: "^[a-fA-F0-9]{16,128}$", options: .regularExpression) != nil,
              var parts = URLComponents(url: base.appendingPathComponent("pair"), resolvingAgainstBaseURL: false)
        else { throw BridgeError.rejected }
        parts.fragment = pair.nonce
        guard let url = parts.url else { throw BridgeError.address }
        let receipt = pair.browserReceipt.flatMap { UUID(uuidString: $0)?.uuidString.lowercased() }
        return (url, receipt)
    }

    func browserStatus(_ receipt: String) async throws -> BrowserStatus {
        if Self.local(base) { try await verifyLocalBridge() }
        struct Reply: Decodable {
            let ok: Bool
            let state: String
            var receivedAtMs: Int64?
            var batchId: String?
        }
        let data = try JSONEncoder().encode(["browserReceipt": receipt])
        let reply: Reply = try await fetch("pair/status", body: data, missing: Reply(ok: false, state: "unsupported"), timeout: 4)
        guard reply.ok else { return .unavailable }
        switch reply.state {
        case "pending": return .pending
        case "redeemed": return .redeemed
        case "verified": return .verified
        case "sent":
            guard let timestamp = reply.receivedAtMs, timestamp > 0,
                  let batch = reply.batchId, batch.first == "#",
                  let number = Int(batch.dropFirst()), number > 0,
                  batch == "#\(number)" else { return .unavailable }
            return .sent(batch, Date(timeIntervalSince1970: Double(timestamp) / 1000))
        case "missing": return .missing
        default: return .unavailable
        }
    }

    /// A single-use Connect link for Foveo for Chrome's Hands, minted by the hub on this Mac. Opening it turns
    /// Hands on in the browser and leaves the browser's Eyes pairing, local or remote, exactly as it is.
    func handsConnectURL() async throws -> URL {
        guard Self.local(base) else { throw BridgeError.address }
        try await verifyLocalBridge()
        struct Link: Decodable { let pairUrl: String }
        let link: Link = try await fetch("pair/create", body: Data(#"{"mode":"hands"}"#.utf8))
        // Only ever a loopback page on this hub's own port, carrying a well-formed one-time code.
        guard let url = URL(string: link.pairUrl),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "http", Self.local(url), parts.port == base.port, parts.path == "/pair",
              parts.query == "mode=hands", parts.user == nil, parts.password == nil,
              parts.fragment?.range(of: "^[a-f0-9]{16,128}$", options: .regularExpression) != nil
        else { throw BridgeError.rejected }
        return url
    }

    /// Unified local Connect link carrying two independent one-use nonces (one Eyes invite, one Hands nonce),
    /// strictly bound to this Mac's loopback Hub so credentials stay separate and partial retries stay safe.
    func connectBothLink() async throws -> (url: URL, eyesURL: URL, handsURL: URL, receipt: String?) {
        guard Self.local(base) else { throw BridgeError.address }
        try await verifyLocalBridge()
        struct Link: Decodable {
            let pairUrl: String
            let eyesPairUrl: String
            let handsPairUrl: String
            let eyesNonce: String
            let handsNonce: String
            let browserReceipt: String?
        }
        let link: Link = try await fetch("pair/create", body: Data(#"{"mode":"connect"}"#.utf8))
        let hex = "^[a-f0-9]{16,128}$"
        guard link.eyesNonce.range(of: hex, options: .regularExpression) != nil,
              link.handsNonce.range(of: hex, options: .regularExpression) != nil,
              let url = URL(string: link.pairUrl),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "http", Self.local(url), parts.port == base.port, parts.path == "/pair",
              parts.query == "mode=connect", parts.user == nil, parts.password == nil,
              parts.fragment == "eyes=\(link.eyesNonce)&hands=\(link.handsNonce)",
              let eyesURL = URL(string: link.eyesPairUrl),
              let handsURL = URL(string: link.handsPairUrl)
        else { throw BridgeError.rejected }
        let receipt = link.browserReceipt.flatMap { UUID(uuidString: $0)?.uuidString.lowercased() }
        return (url, eyesURL, handsURL, receipt)
    }
}
