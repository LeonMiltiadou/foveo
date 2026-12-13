import Foundation
import Network
import Observation

struct NearbyMachine: Identifiable, Hashable, Sendable {
    let address: URL
    let network: String
    var supportsTailscalePair = false
    var canConnectDirectly: Bool { network == "Tailscale" && supportsTailscalePair }
    var id: String { address.host ?? address.absoluteString }
    var name: String { id.components(separatedBy: ".").first ?? id }
    var title: String { name + " · " + network }

    private static let httpsPorts = [443, 8443, 8448]
    private static let tailscalePorts = httpsPorts + [47832]

    var portPreference: Int {
        Self.tailscalePorts.firstIndex(of: address.port ?? 443) ?? Self.tailscalePorts.count
    }

    static func bonjour(_ host: String, advertisedPort: Int) -> [Self] {
        let ports = [advertisedPort] + httpsPorts.filter { $0 != advertisedPort }
        return candidates(host, network: "Nearby", ports: ports)
    }

    static func candidates(_ dnsName: String, network: String, ports: [Int]) -> [Self] {
        let host = dnsName.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty, host.utf8.count <= 253,
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && $0.utf8.count <= 63 && $0.first != "-" && $0.last != "-" &&
                  $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
              }) else { return [] }
        return ports.compactMap { port in
            let suffix = port == 443 ? "" : ":\(port)"
            guard let url = try? BridgeClient.endpoint("https://\(host)\(suffix)"), !BridgeClient.local(url) else { return nil }
            return Self(address: url, network: network)
        }
    }

    static func tailscale(_ data: Data) -> [Self] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? JSONObject,
              let me = root["Self"] as? JSONObject,
              let peers = root["Peer"] as? [String: JSONObject] else { return [] }

        // Tagged machines have synthetic owners. Match the full MagicDNS suffix after
        // the machine label, so a shared node or a nested foreign domain cannot match.
        func labels(_ machine: JSONObject) -> [Substring] {
            var name = machine.string("DNSName").lowercased()
            if name.hasSuffix(".") { name.removeLast() }
            return name.split(separator: ".", omittingEmptySubsequences: false)
        }
        let own = labels(me)
        guard own.count >= 3, own.allSatisfy({ !$0.isEmpty }) else { return [] }
        return peers.values.flatMap { peer -> [Self] in
            guard peer["Online"] as? Bool == true, peer["ShareeNode"] as? Bool != true else { return [] }
            let name = labels(peer)
            guard name.count == own.count, !name[0].isEmpty, name[0] != own[0],
                  name.dropFirst() == own.dropFirst() else { return [] }
            return candidates(peer.string("DNSName"), network: "Tailscale", ports: tailscalePorts)
        }
    }

    static func readTailscale() -> [Self] {
        let paths = ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale",
                     "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
        for path in paths where FileManager.default.isExecutableFile(atPath: path) {
            if let status = readStatus(at: path) { return tailscale(status) }
        }
        return []
    }

    private static func readStatus(at path: String) -> Data? {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["status", "--json"]
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "dumb"
        process.environment = environment
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if process.isRunning { process.terminate() }
        }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 && !output.isEmpty ? output : nil
    }

    // A public health response alone cannot tell us whether one-click pairing is available.
    func identified() async -> Self? {
        guard (try? BridgeClient.endpoint(address.absoluteString)) != nil else { return nil }
        struct Identity: Decodable {
            let ok: Bool
            let service: String
            let tailscalePair: Bool?
        }
        func probe(_ url: URL) async throws -> Identity? {
            var request = URLRequest(url: url, timeoutInterval: 2)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await BridgeClient.discoverySession.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let reply = try? JSONDecoder().decode(Identity.self, from: data),
                  reply.ok, reply.service == "foveo" else { return nil }
            return reply
        }
        if let challenge = try? randomHex(16) {
            let url = address.appendingPathComponent("identify")
                .appending(queryItems: [URLQueryItem(name: "challenge", value: challenge)])
            if let reply = try? await probe(url) {
                return Self(address: address, network: network, supportsTailscalePair: reply.tailscalePair ?? false)
            }
        }
        // Older machines may close the identify connection but still expose public health.
        guard !Task.isCancelled, (try? await probe(address.appendingPathComponent("health"))) != nil else { return nil }
        return Self(address: address, network: network)
    }
}

@MainActor @Observable
final class PeerDiscovery: NSObject, @preconcurrency NetServiceDelegate {
    private(set) var searching = false
    var machines: [NearbyMachine] = []
    private var browser: NWBrowser?
    private var resolving = [NetService]()
    private var probes = [Task<Void, Never>]()

    func run() async {
        guard Outside.allows("peer-discovery") else { return }
        stop()
        let search = NWBrowser(for: .bonjour(type: "_foveo._tcp", domain: nil), using: .tcp)
        browser = search
        searching = true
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
        // Give the initial probes and Bonjour a chance before offering manual entry.
        try? await Task.sleep(for: .seconds(2))
        guard !Task.isCancelled, browser === search else { return }
        searching = false
        try? await Task.sleep(for: .seconds(28))
    }

    private func stop() {
        searching = false
        browser?.cancel()
        browser = nil
        resolving.forEach { $0.stop() }
        resolving.removeAll()
        probes.forEach { $0.cancel() }
        probes.removeAll()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard resolving.contains(sender), let host = sender.hostName else { return }
        probe(NearbyMachine.bonjour(host, advertisedPort: sender.port))
    }

    private func probe(_ candidates: [NearbyMachine]) {
        for machine in Set(candidates) {
            probes.append(Task {
                guard let machine = await machine.identified(), !Task.isCancelled else { return }
                recordAvailable(machine)
            })
        }
    }

    // Requests run concurrently. Keep the preferred verified endpoint even if it replied first.
    func recordAvailable(_ machine: NearbyMachine) {
        if let index = machines.firstIndex(where: { $0.id == machine.id }) {
            let current = machines[index]
            if machine.canConnectDirectly != current.canConnectDirectly {
                if machine.canConnectDirectly { machines[index] = machine }
            } else if machine.portPreference < current.portPreference { machines[index] = machine }
        } else {
            machines.append(machine)
            machines.sort { $0.title < $1.title }
        }
    }
}
