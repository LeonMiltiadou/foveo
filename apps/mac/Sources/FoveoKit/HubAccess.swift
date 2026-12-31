import CryptoKit
import Foundation
import FoveoTransport

/// What a hub token may do. `eyes` is everything the capture inbox offered before Hands existed.
/// The four `hands:` scopes match the Node hub's, so one token vocabulary covers both hubs.
enum HubScope: String, CaseIterable, Sendable {
    case eyes
    case handsRead = "hands:read"
    case handsRun = "hands:run"
    case handsDecide = "hands:decide"
    case handsExecutor = "hands:executor"
}

/// What a route needs. `anyOf` mirrors the Node hub, where some routes take either of two scopes.
enum HubRequirement: Equatable {
    case admin
    case anyOf([HubScope])
}

/// Who is calling. The master token is admin. A paired device carries only the scopes it was issued.
/// `connectLink` is Foveo for Chrome holding a single-use Connect link: it may only enroll Hands, once.
struct HubPrincipal: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case admin, device, connectLink }

    let kind: Kind
    let id: String
    let scopes: Set<HubScope>
    /// The one surface an executor token was made for.
    var surface: String?

    static let admin = HubPrincipal(kind: .admin, id: "admin", scopes: Set(HubScope.allCases))
    static let connectLink = HubPrincipal(kind: .connectLink, id: "connect-link", scopes: [])

    /// What an MCP session may hold: read and run, plus the Eyes tools. Never admin, never a decision,
    /// never the executor channel, whatever token the client connected with.
    private static let mcpScopes: Set<HubScope> = [.eyes, .handsRead, .handsRun]

    var forMCPSession: HubPrincipal {
        HubPrincipal(kind: .device, id: id, scopes: scopes.intersection(Self.mcpScopes))
    }

    func permits(_ requirement: HubRequirement) -> Bool {
        switch requirement {
        case .admin: kind == .admin
        case .anyOf(let wanted): wanted.contains { scopes.contains($0) }
        }
    }
}

/// One table says what every route needs, so a new route cannot be served without a decision.
enum HubAccess {
    private static let eyesPaths: Set<String> = [
        "/health", "/captures", "/pins", "/pins/resolve", "/batches", "/batches/thumbnail", "/batches/resolve",
        "/batches/reopen", "/batches/clear-resolved", "/targets", "/pair/create", "/pair/status", "/mcp"
    ]

    static func requirement(method: String, path: String) -> HubRequirement {
        if path == "/v1/hands" || path.hasPrefix("/v1/hands/") { return handsRequirement(method: method, path: path) }
        if path == "/devices" || path.hasPrefix("/devices/") || path == "/pair/code" { return .admin }
        return .anyOf([.eyes])
    }

    private static func handsRequirement(method: String, path: String) -> HubRequirement {
        switch (method, path) {
        case ("GET", "/v1/hands/status"), ("POST", "/v1/hands/look"): return .anyOf([.handsRead])
        case ("POST", "/v1/hands/plans"), ("POST", "/v1/hands/session/end"): return .anyOf([.handsRun])
        case ("POST", "/v1/hands/session/resume"): return .anyOf([.handsDecide])
        case ("POST", "/v1/hands/session/press"): return .anyOf([.handsDecide])
        case ("GET", "/v1/hands/events"): return .anyOf([.handsRead, .handsDecide])
        case ("POST", HandsOrigin.enrollPath): return .admin
        default: break
        }
        if path.hasPrefix("/v1/hands/executor/") { return .anyOf([.handsExecutor]) }
        if path.hasPrefix("/v1/hands/decisions/") { return .anyOf([.handsDecide]) }
        if path.hasPrefix("/v1/hands/plans/") {
            if method == "GET" { return .anyOf([.handsRun, .handsRead]) }
            if path.hasSuffix("/stop") { return .anyOf([.handsRun]) }
        }
        // Token minting and anything not named here stays with the person at the keyboard.
        return .admin
    }
}

/// Which browser origins may reach Hands. Browsers never reach the driver routes. The executor
/// channel takes exactly the one extension id pinned in hands.json, and nothing else.
enum HandsOrigin {
    static func isHandsPath(_ path: String) -> Bool { path == "/v1/hands" || path.hasPrefix("/v1/hands/") }
    static func isExecutorPath(_ path: String) -> Bool { path.hasPrefix("/v1/hands/executor/") }

    /// The pinned extension id from hands.json. Missing, unreadable or malformed means nothing is pinned.
    static func pinnedExtensionID(in directory: URL) -> String? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("hands.json")),
              let policy = try? JSONSerialization.jsonObject(with: data) as? JSONObject,
              let id = policy["pinnedExtensionId"] as? String,
              id.range(of: "^[a-p]{32}$", options: .regularExpression) != nil else { return nil }
        return id
    }

    /// Foveo for Chrome's Hands switch enrolls from its own origin before anything is pinned.
    static let enrollPath = "/v1/hands/executor/enroll"

    static func extensionID(origin: String?) -> String? {
        guard let origin, let match = origin.wholeMatch(of: #/chrome-extension:\/\/([a-p]{32})/#) else { return nil }
        return String(match.output.1)
    }

    static func allows(origin: String, path: String, pinnedExtensionID: String?) -> Bool {
        if path == enrollPath, extensionID(origin: origin) != nil { return true }
        guard isExecutorPath(path), let pinnedExtensionID else { return false }
        return origin == "chrome-extension://" + pinnedExtensionID
    }
}

/// Per-device tokens in `devices.json`, the same file and shape the Node hub writes: only a hash of
/// each token is stored, and the token is shown once. A device without a `scopes` field was issued
/// before scopes existed and keeps exactly what it always had, the Eyes routes.
/// Touched only on the hub queue.
final class HubDevices {
    /// What pairing hands out. Deciding and the executor channel are never granted by pairing.
    static let pairingScopes: [HubScope] = [.eyes]
    private static let usedInterval: TimeInterval = 10

    let store: LocalInboxStore
    private var seen = [String: Date]()
    private var cached: (stamp: String, devices: [JSONObject])?

    init(store: LocalInboxStore) { self.store = store }

    private var file: URL { store.directory.appendingPathComponent("devices.json") }

    static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func stamp() -> String {
        var info = stat()
        guard stat(file.path, &info) == 0 else { return "none" }
        return "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec):\(info.st_size):\(info.st_ino)"
    }

    /// A missing file is an empty list. Anything unreadable stops here, so it is never overwritten.
    private func read() throws -> [JSONObject] {
        let now = stamp()
        if let cached, cached.stamp == now { return cached.devices }
        let devices: [JSONObject]
        if let data = try PrivateFile.read(file) {
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [JSONObject] else { throw InboxError.storage }
            devices = parsed
        } else { devices = [] }
        cached = (now, devices)
        return devices
    }

    private func write(_ devices: [JSONObject]) throws {
        let data = try JSONSerialization.data(withJSONObject: devices, options: [.prettyPrinted, .sortedKeys])
        try PrivateFile.write(data + Data("\n".utf8), to: file)
        cached = nil
    }

    private static func now() -> String {
        Date().ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true))
    }

    func issue(label: String, scopes: [HubScope], browser: [String: String]? = nil) throws -> (token: String, deviceId: String) {
        try store.locked {
            let token = try randomHex(32)
            let id = UUID().uuidString.lowercased()
            var devices = try read()
            var device: JSONObject = ["id": id, "label": label, "tokenHash": Self.hash(token), "createdAt": Self.now(),
                                      "lastUsedAt": NSNull(), "scopes": scopes.map(\.rawValue)]
            if let browser { device["browser"] = browser }
            devices.append(device)
            try write(devices)
            return (token, id)
        }
    }

    /// The principal behind a device token, or nil when no device holds it.
    func authenticate(_ token: String) -> HubPrincipal? {
        guard token.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
              let devices = try? read() else { return nil }
        let hash = Self.hash(token)
        var match: JSONObject?
        // Compare every entry so timing does not say how far down the list a hash sits.
        for device in devices where HubIdentity.matches(device.string("tokenHash"), hash) { match = device }
        guard let match, case let id = match.string("id"), !id.isEmpty else { return nil }
        let scopes: Set<HubScope> = (match["scopes"] as? [String]).map { Set($0.compactMap(HubScope.init(rawValue:))) } ?? [.eyes]
        markUsed(id)
        return HubPrincipal(kind: .device, id: id, scopes: scopes)
    }

    // Coalesced, and never worth failing a request over.
    private func markUsed(_ id: String) {
        let moment = Date()
        if let last = seen[id], moment.timeIntervalSince(last) < Self.usedInterval { return }
        seen[id] = moment
        try? store.locked {
            var devices = try read()
            guard let index = devices.firstIndex(where: { $0.string("id") == id }) else { return }
            devices[index]["lastUsedAt"] = Self.now()
            try write(devices)
        }
    }

    func browserStatus(owner: String, receipt: String) throws -> JSONObject {
        for device in try read() {
            guard let browser = device["browser"] as? JSONObject,
                  browser.string("owner") == owner, browser.string("receipt") == receipt else { continue }
            if let timestamp = browser["receivedAtMs"] as? NSNumber {
                return ["state": "sent", "receivedAtMs": timestamp, "batchId": browser.string("batchId")]
            }
            return ["state": device["lastUsedAt"] is String ? "verified" : "redeemed"]
        }
        return ["state": "missing"]
    }

    func browserReceived(_ id: String, batch: String) throws {
        try store.locked {
            var devices = try read()
            guard let index = devices.firstIndex(where: { $0.string("id") == id }),
                  var browser = devices[index]["browser"] as? JSONObject else { return }
            browser["batchId"] = batch
            browser["receivedAtMs"] = Int64(Date().timeIntervalSince1970 * 1000)
            devices[index]["browser"] = browser
            try write(devices)
        }
    }

    func list() throws -> [JSONObject] {
        try read().map { $0.fields("id", "label", "createdAt", "lastUsedAt", "scopes") }
    }

    func revoke(_ id: String) throws -> Bool {
        try store.locked {
            let devices = try read()
            let remaining = devices.filter { $0.string("id") != id }
            guard remaining.count != devices.count else { return false }
            try write(remaining)
            seen[id] = nil
            return true
        }
    }
}
