import Foundation
import Security

enum BridgeError: LocalizedError, Equatable {
    case address, remoteAddress, keychain, notPaired(local: Bool), unauthorized, unreachable, image, pngLimit, batchLimit, rejected

    var errorDescription: String? {
        switch self {
        case .address: "Check the address in Settings → AI & Chrome."
        case .remoteAddress: "Enter the HTTPS address of the machine running Foveo."
        case .keychain: "Allow Keychain access so Foveo can connect to your AI."
        case .notPaired(true): "Open Settings → AI & Chrome to set up your AI on this Mac."
        case .notPaired(false): "Pair your remote machine in Settings → AI & Chrome."
        case .unauthorized: "Reconnect your inbox in Settings → AI & Chrome."
        case .unreachable: "Can’t reach your AI inbox. Check Settings → AI & Chrome."
        case .image: "Couldn’t read an image or its edits. Check each screenshot before sharing."
        case .pngLimit: "A PNG exceeds 18 MiB. Capture a smaller area."
        case .batchLimit: "The request exceeds 24 MiB. Send fewer or smaller screenshots."
        case .rejected: "Foveo couldn’t complete the request. Check your connection and try again."
        }
    }
}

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

struct BridgeReceipt: Decodable {
    let batchId: String
    let prompt: String
    let dispatched: Bool?
    let targetName: String?
}

/// Never forward custom authentication headers or captures through a redirect.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct BridgeClient: Sendable {
    static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
    private let base: URL
    let token: String

    static func local(_ url: URL) -> Bool {
        ["127.0.0.1", "localhost", "[::1]"].contains(url.host?.lowercased())
    }

    static func endpoint(_ address: String) throws -> URL {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines), encodingInvalidCharacters: false),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              (1...65535).contains(url.port ?? 80),
              url.scheme == "https" || (url.scheme == "http" && local(url)) else { throw BridgeError.address }
        return url
    }

    init(url: URL, manualToken: String, config: URL = LocalInboxStore.directory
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

    func request(_ path: String, body: Data? = nil) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData,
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

    private func fetch<T: Decodable>(_ path: String, body: Data? = nil) async throws -> T {
        let result: (Data, URLResponse)
        do { result = try await Self.session.data(for: request(path, body: body)) }
        catch { throw BridgeError.unreachable }
        switch (result.1 as? HTTPURLResponse)?.statusCode {
        case 200, 201:
            guard let value = try? JSONDecoder().decode(T.self, from: result.0) else { throw BridgeError.rejected }
            return value
        case 413: throw BridgeError.batchLimit
        case 401, 403: throw BridgeError.unauthorized
        default: throw BridgeError.rejected
        }
    }

    func targets() async throws -> [BridgeTarget] {
        struct List: Decodable { let enabled: Bool; let targets: [BridgeTarget] }
        let list: List = try await fetch("targets")
        return list.enabled ? list.targets : []
    }

    var inboxLocation: String {
        Self.local(base) ? "this Mac" : (base.host ?? "the remote machine")
    }

    func checkHealth() async throws {
        struct Health: Decodable { let ok: Bool; let service: String }
        let health: Health = try await fetch("health")
        guard health.ok, health.service == "foveo" else { throw BridgeError.rejected }
    }

    func connectedTargets() async throws -> [BridgeTarget] {
        try await checkHealth()
        return try await targets()
    }

    var isDefaultInbox: Bool { base.absoluteString == BridgeSettings.defaultURL }

    func send(_ batch: DesktopBatch) async throws -> BridgeReceipt {
        if isDefaultInbox { try await verifyLocalBridge() }
        let receipt: BridgeReceipt = try await fetch("captures", body: batch.encoded())
        guard !receipt.prompt.isEmpty, !receipt.batchId.isEmpty else { throw BridgeError.rejected }
        return receipt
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
        var request = URLRequest(url: url.appendingPathComponent("pair/redeem"), timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["code": code])
        let (data, response) = try await BridgeClient.session.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 429: throw PairError.limited
        case 401: throw PairError.expired
        case 200:
            struct Result: Decodable { let ok: Bool; let token: String }
            guard let result = try? JSONDecoder().decode(Result.self, from: data), result.ok,
                  result.token.count >= 16, result.token.rangeOfCharacter(from: .controlCharacters) == nil
            else { throw BridgeError.rejected }
            return result.token
        default: throw BridgeError.rejected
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
    func verifyLocalBridge() async throws {
        let challenge = try randomHex(16)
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

    func chromePairURL() async throws -> URL {
        try await verifyLocalBridge()
        struct Pair: Decodable { let nonce: String }
        let pair: Pair = try await fetch("pair/create", body: Data("{}".utf8))
        guard pair.nonce.range(of: "^[a-fA-F0-9]{16,128}$", options: .regularExpression) != nil,
              var parts = URLComponents(url: base.appendingPathComponent("pair"), resolvingAgainstBaseURL: false)
        else { throw BridgeError.rejected }
        parts.fragment = pair.nonce
        guard let url = parts.url else { throw BridgeError.address }
        return url
    }
}

extension BridgeClient {
    // A local Claude Desktop server uses newline-delimited JSON. No secrets in process arguments.
    func relay(_ line: String) async throws -> Data? {
        var outbound = request("mcp", body: Data(line.utf8))
        outbound.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        let (data, response) = try await Self.session.data(for: outbound)
        if (response as? HTTPURLResponse)?.statusCode == 202 { return nil }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BridgeError.rejected }
        if response.mimeType == "text/event-stream" {
            let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            guard let event = lines.first(where: { $0.hasPrefix("data:") }) else { throw BridgeError.rejected }
            return Data(event.dropFirst(5).utf8)
        }
        return data
    }
}
