import Foundation
import Network
import Observation

struct NearbyMachine: Identifiable, Hashable, Sendable {
    let address: URL
    let network: String
    var id: String { address.host ?? address.absoluteString }
    var title: String { (id.components(separatedBy: ".").first ?? id) + " · " + network }

    static func candidates(_ dnsName: String, network: String, ports: [Int]) -> [Self] {
        let host = dnsName.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty, host.utf8.count <= 253,
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && $0.utf8.count <= 63 && $0.first != "-" && $0.last != "-" &&
                  $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
              }) else { return [] }
        return ports.compactMap { port in
            guard let url = try? BridgeClient.endpoint("https://\(host):\(port)"), !BridgeClient.local(url) else { return nil }
            return Self(address: url, network: network)
        }
    }

    static func tailscale(_ data: Data) -> [Self] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? JSONObject,
              let me = root["Self"] as? JSONObject, let user = me["UserID"] as? Int, user > 0,
              let peers = root["Peer"] as? [String: JSONObject] else { return [] }
        return peers.values.flatMap { peer -> [Self] in
            guard peer["Online"] as? Bool == true, peer["UserID"] as? Int == user,
                  peer.string("DNSName") != me.string("DNSName") else { return [] }
            return candidates(peer.string("DNSName"), network: "Tailscale", ports: [8448, 47832])
        }
    }

    static func readTailscale() -> [Self] {
        let paths = ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
        guard let path = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else { return [] }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["status", "--json"]
        process.environment = ["TERM": "dumb"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return [] }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if process.isRunning { process.terminate() }
        }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? tailscale(output) : []
    }

    // Never send credentials to a candidate. Older bridges require auth even for health.
    func available() async -> Bool {
        func probe(_ url: URL) async throws -> (Data, Int) {
            var request = URLRequest(url: url, timeoutInterval: 2)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await BridgeClient.session.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        do {
            var (body, status) = try await probe(address.appendingPathComponent("health"))
            if status == 401 || status == 403 {
                let challenge = try randomHex(16)
                (body, status) = try await probe(address.appendingPathComponent("identify")
                    .appending(queryItems: [URLQueryItem(name: "challenge", value: challenge)]))
            }
            guard status == 200, let reply = try JSONSerialization.jsonObject(with: body) as? JSONObject else { return false }
            return reply.string("service") == "foveo" && reply["ok"] as? Bool == true
        } catch { return false }
    }
}

@MainActor @Observable
final class PeerDiscovery: NSObject, @preconcurrency NetServiceDelegate {
    var machines: [NearbyMachine] = []
    private var browser: NWBrowser?
    private var resolving = [NetService]()
    private var probes = [Task<Void, Never>]()

    func run() async {
        guard Outside.allows("peer-discovery") else { return }
        stop()
        let search = NWBrowser(for: .bonjour(type: "_foveo._tcp", domain: nil), using: .tcp)
        browser = search
        machines = []
        search.browseResultsChangedHandler = { [weak self, weak search] results, _ in
            Task { @MainActor in
                guard let self, let search, self.browser === search else { return }
                self.resolving.forEach { $0.stop() }
                self.resolving = results.compactMap { result in
                    guard case let .service(name, type, domain, _) = result.endpoint else { return nil }
                    let service = NetService(domain: domain, type: type, name: name)
                    service.delegate = self
                    service.resolve(withTimeout: 3)
                    return service
                }
            }
        }
        search.start(queue: .main)
        defer { if browser === search { stop() } }
        let candidates = await Task.detached(priority: .utility) { NearbyMachine.readTailscale() }.value
        guard !Task.isCancelled, browser === search else { return }
        probe(candidates)
        try? await Task.sleep(for: .seconds(30))
    }

    private func stop() {
        browser?.cancel()
        browser = nil
        resolving.forEach { $0.stop() }
        resolving.removeAll()
        probes.forEach { $0.cancel() }
        probes.removeAll()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard resolving.contains(sender), let host = sender.hostName else { return }
        probe(NearbyMachine.candidates(host, network: "Nearby", ports: Array(Set([sender.port, 8448]))))
    }

    private func probe(_ candidates: [NearbyMachine]) {
        for machine in Set(candidates) {
            probes.append(Task {
                guard await machine.available(), !Task.isCancelled else { return }
                if let index = machines.firstIndex(where: { $0.id == machine.id }) {
                    if machine.address.port == 8448 { machines[index] = machine }
                } else {
                    machines.append(machine)
                    machines.sort { $0.title < $1.title }
                }
            })
        }
    }
}
