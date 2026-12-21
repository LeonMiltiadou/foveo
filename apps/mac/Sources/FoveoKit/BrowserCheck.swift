import SwiftUI

/// The receipt identifies one invitation. It cannot redeem the link or access the Inbox.
struct BrowserLink: Codable {
    static let key = "chrome.pairedHub"
    let hub: String
    let receipt: String?

    enum History: Equatable {
        case noLink, sameHub, otherHub(String)
    }

    static func address(_ raw: String) -> String {
        guard let endpoint = try? BridgeClient.endpoint(raw),
              var url = URLComponents(url: endpoint, resolvingAgainstBaseURL: false), let host = url.host else { return "" }
        url.host = host.lowercased()
        if url.path == "/" { url.path = "" }
        return url.string ?? ""
    }

    static func read(_ raw: String?) -> BrowserLink? {
        guard let raw, !raw.isEmpty else { return nil }
        if let link = try? JSONDecoder().decode(Self.self, from: Data(raw.utf8)) { return link }
        // Older versions saved just the address, even for an unused link.
        return BrowserLink(hub: address(raw), receipt: nil)
    }

    static func record(hub: String, defaults: UserDefaults, receipt: String? = nil) {
        let link = BrowserLink(hub: address(hub), receipt: receipt)
        if let data = try? JSONEncoder().encode(link) {
            defaults.set(String(decoding: data, as: UTF8.self), forKey: key)
        }
    }

    @MainActor static func history(current: String, lastLink: String?) -> History {
        guard let link = read(lastLink) else { return .noLink }
        if address(current) == link.hub { return .sameHub }
        if link.hub == address(BridgeSettings.defaultURL) { return .otherHub("This Mac") }
        guard let url = URL(string: link.hub), let host = url.host else { return .otherHub("another Hub") }
        return .otherHub(url.port == nil && url.path.isEmpty ? InboxActivity.displayHost(host) : link.hub)
    }
}

enum BrowserStatus: Sendable, Equatable {
    case unknown, otherHub(String), checking, pending, redeemed, verified, sent(String, Date)
    case missing, unavailable, offline

    var title: String {
        switch self {
        case .unknown, .unavailable: "Browser not verified"
        case .otherHub: "Check browser destination"
        case .checking: "Checking browser access"
        case .pending: "Waiting for browser"
        case .redeemed: "Browser link used"
        case .verified: "Browser access verified"
        case .sent: "Browser pin received"
        case .missing: "Check browser link"
        case .offline: "Can’t check browser"
        }
    }

    var linked: Bool {
        switch self {
        case .verified, .sent, .redeemed: true
        default: false
        }
    }

    /// True when the Hub observed authenticated browser verification or a real delivered batch, never a
    /// minted-only link. Eyes is stateless HTTP (no persistent socket), so receipt verification is the
    /// Hub's strongest Eyes signal; live persistent connectivity comes from Hands when Hands is on.
    var isVerified: Bool {
        switch self {
        case .verified, .sent: true
        default: false
        }
    }

    func detail(_ destination: String) -> String {
        let verify = "Click Check to compare Hub addresses. If they match, send a test pin and look for it in AI Inbox."
        switch self {
        case .unknown: return "Already paired? " + verify
        case .otherHub(let other): return "Last link was for \(other). " + verify
        case .checking: return "Asking \(destination) about the last link."
        case .pending: return "The last link for \(destination) is unused. Already paired? Click Check to compare Hub addresses."
        case .redeemed: return "A browser used the link for \(destination). Open the extension to check its access."
        case .verified: return "A browser used this link to reach \(destination). Send a test pin to confirm delivery."
        case .sent(let batch, let date):
            return "\(destination) received \(batch) from this link on \(date.formatted(date: .abbreviated, time: .shortened)). Missing a newer pin? Check the Hub in that browser profile."
        case .missing: return "\(destination) no longer recognizes the last link. Check the extension and pair again if it asks."
        case .unavailable: return "No receipt for this link. " + verify
        case .offline: return "Use Copy to keep your note. Check your connection to \(destination) before trying again."
        }
    }
}

@MainActor @Observable
final class BrowserCheck {
    private var record: String?
    private var result: BrowserStatus = .checking
    @ObservationIgnored private var generation = UUID()

    func status(hub: String, record: String?, online: Bool) -> BrowserStatus {
        guard online else { return .offline }
        switch BrowserLink.history(current: hub, lastLink: record) {
        case .noLink: return .unknown
        case .otherHub(let other): return .otherHub(other)
        case .sameHub:
            guard let receipt = BrowserLink.read(record)?.receipt, UUID(uuidString: receipt) != nil else { return .unavailable }
            return self.record == record ? result : .checking
        }
    }

    func reset() {
        generation = UUID()
        record = nil
        result = .checking
    }

    func refresh(hub: String, record: String?, client: BridgeClient) async {
        await refresh(hub: hub, record: record, base: client.base) { try await client.browserStatus($0) }
    }

    func refresh(hub: String, record: String?, base: URL,
                 read: (String) async throws -> BrowserStatus) async {
        let request = UUID()
        generation = request
        guard let link = BrowserLink.read(record), link.hub == BrowserLink.address(hub),
              link.hub == BrowserLink.address(base.absoluteString),
              let receipt = link.receipt, UUID(uuidString: receipt) != nil else { reset(); return }
        let reply: BrowserStatus
        do { reply = try await read(receipt) }
        catch BridgeError.unreachable { reply = .offline }
        catch { reply = .unavailable }
        guard !Task.isCancelled, generation == request else { return }
        self.record = record
        result = reply
    }
}
