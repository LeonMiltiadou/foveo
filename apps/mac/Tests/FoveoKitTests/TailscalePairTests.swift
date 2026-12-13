import Foundation
import Network
import Testing
@testable import FoveoKit

/// Exercise the actual HTTP client without contacting a peer or using the user's credentials.
private final class PairServer {
    let listener: NWListener
    let token = UUID().uuidString
    private let queue = DispatchQueue(label: "pair-test")

    init(advertised: Bool? = true, status: Int = 200, healthy: Bool = true, legacy: Bool = false) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [queue, token] connection in
            connection.start(queue: queue)
            let request = HubRequest()
            func respond() throws -> HubResponse {
                if request.url.path == "/health" {
                    #expect(request.method == "GET")
                    if legacy {
                        #expect(request.headers["authorization"] == nil && request.headers["x-foveo-token"] == nil)
                        return try .json(["ok": true, "service": "foveo"])
                    }
                    guard request.headers["x-foveo-token"] == token,
                          request.headers["authorization"] == "Bearer " + token else { return .error(401) }
                    return try .json(["ok": healthy, "service": "foveo"])
                }
                #expect(request.headers["authorization"] == nil)
                #expect(request.headers["x-foveo-token"] == nil)
                switch (request.method, request.url.path) {
                case ("GET", "/identify"):
                    let challenge = try #require(request.url.queryItems?.first { $0.name == "challenge" }?.value)
                    #expect(challenge.count == 32 && challenge.allSatisfy(\.isHexDigit))
                    var reply: JSONObject = ["ok": true, "service": "foveo", "proof": HubIdentity.proof(token, challenge: challenge)]
                    if let advertised { reply["tailscalePair"] = advertised }
                    return try .json(reply)
                case ("POST", "/pair/tailscale"):
                    #expect(request.headers["content-type"] == "application/json")
                    let body = try request.json()
                    #expect(body.count == 1 && !body.string("label").isEmpty)
                    guard status == 200 else { return .error(status) }
                    return try .json(["ok": true, "token": token, "deviceId": UUID().uuidString,
                                      "label": body.string("label"), "url": "https://studio.example.ts.net"])
                default:
                    Issue.record("Unexpected request")
                    return .error(404)
                }
            }
            func receive() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, done, error in
                    guard let data, error == nil else { connection.cancel(); return }
                    do {
                        guard try request.append(data) else {
                            if done { connection.cancel() } else { receive() }
                            return
                        }
                        if legacy && request.url.path == "/identify" {
                            connection.cancel()
                            return
                        }
                        connection.send(content: try respond().bytes(origin: nil), completion: .contentProcessed { _ in
                            connection.cancel()
                        })
                    } catch {
                        Issue.record(error)
                        connection.cancel()
                    }
                }
            }
            receive()
        }
    }

    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready, .failed, .cancelled, .waiting:
                    listener.stateUpdateHandler = nil
                    if case .ready = state, let port = listener.port {
                        continuation.resume(returning: URL(string: "http://127.0.0.1:\(port.rawValue)")!)
                    } else { continuation.resume(throwing: BridgeError.unreachable) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }
}

@MainActor
struct TailscalePairTests {
    let machine = NearbyMachine(address: URL(string: "https://studio.example.ts.net")!,
                                network: "Tailscale", supportsTailscalePair: true)

    @Test(arguments: [true, false, nil] as [Bool?])
    func discoveryReadsCapability(_ advertised: Bool?) async throws {
        let server = try PairServer(advertised: advertised)
        defer { server.listener.cancel() }
        let candidate = NearbyMachine(address: try await server.start(), network: "Tailscale")
        let found = try #require(await candidate.identified())
        #expect(found.supportsTailscalePair == (advertised ?? false))
    }

    @Test func publicHealthStillFindsPeersThatDropIdentify() async throws {
        let server = try PairServer(legacy: true)
        defer { server.listener.cancel() }
        let candidate = NearbyMachine(address: try await server.start(), network: "Tailscale")
        let found = try #require(await candidate.identified())
        #expect(found == candidate && !found.canConnectDirectly)
    }

    @Test func oneClickConnectsAndPersistsOnlyAfterHealthSucceeds() async throws {
        let server = try PairServer()
        defer { server.listener.cancel() }
        let base = try await server.start()
        let setup = BridgeSetup(saved: BridgeSettings.defaultURL)
        setup.remote = true
        setup.discovery.recordAvailable(machine)
        var writes = 0
        await setup.connect(machine, pair: { address, label in
            #expect(setup.connecting == machine.id && setup.checking)
            #expect(address == machine.address)
            #expect(label == (Host.current().localizedName ?? "Mac"))
            return try await BridgeClient.pairViaTailscale(base: base, label: label)
        }, save: { url, token in
            #expect(url == machine.address && token == server.token)
            writes += 1
        })
        #expect(writes == 1)
        #expect(setup.code.isEmpty && setup.token.isEmpty)
        #expect(setup.remote && setup.connected && setup.saved == machine.address.absoluteString)
        #expect(setup.connectedHost == machine.id)
        #expect(!setup.checking && setup.connecting == nil && !setup.manualExpanded)
    }

    @Test func oneClickConnectWorksDirectlyFromThisMac() async throws {
        let server = try PairServer()
        defer { server.listener.cancel() }
        let base = try await server.start()
        let setup = BridgeSetup(saved: BridgeSettings.defaultURL)
        setup.connected = true
        #expect(setup.usingLocal && !setup.remote && !setup.manualExpanded)
        setup.discovery.recordAvailable(machine)
        var writes = 0
        await setup.connect(machine, pair: { address, label in
            #expect(address == machine.address)
            return try await BridgeClient.pairViaTailscale(base: base, label: label)
        }, save: { url, token in
            #expect(url == machine.address && token == server.token)
            writes += 1
        })
        #expect(writes == 1)
        #expect(setup.remote && setup.connected && setup.connectedHost == machine.id)
        #expect(!setup.usingLocal && !setup.manualExpanded)
    }

    @Test(arguments: [403, 404])
    func declinedPairingOpensManualEntry(_ status: Int) async throws {
        let server = try PairServer(status: status)
        defer { server.listener.cancel() }
        let base = try await server.start()
        let setup = BridgeSetup(saved: BridgeSettings.defaultURL)
        setup.remote = true
        setup.discovery.recordAvailable(machine)
        #expect(!setup.manualExpanded)
        await setup.connect(machine, pair: { _, label in
            try await BridgeClient.pairViaTailscale(base: base, label: label)
        }, save: { _, _ in Issue.record("Declined pairing was saved") })
        #expect(setup.manualExpanded && setup.manualHint != nil)
        #expect(setup.address == machine.address.absoluteString && setup.usingLocal)
        #expect(!setup.connected && !setup.checking && setup.status == nil)
    }

    @Test func invalidHealthDoesNotReplaceTheCurrentConnection() async throws {
        let server = try PairServer(healthy: false)
        defer { server.listener.cancel() }
        let base = try await server.start()
        let setup = BridgeSetup(saved: "https://office.example.com")
        setup.connected = true
        await setup.connect(machine, pair: { _, label in
            try await BridgeClient.pairViaTailscale(base: base, label: label)
        }, save: { _, _ in Issue.record("Unverified pairing was saved") })
        #expect(setup.connectedHost == "office.example.com")
        #expect(setup.status != nil && !setup.checking)
    }

    @Test func discoveryKeepsTheOneClickPortInEitherOrder() {
        let direct = NearbyMachine(address: URL(string: "https://studio.example.ts.net:8443")!,
                                   network: "Tailscale", supportsTailscalePair: true)
        let legacy = NearbyMachine(address: machine.address, network: "Tailscale")
        for order in [[legacy, direct], [direct, legacy]] {
            let discovery = PeerDiscovery()
            for candidate in order { discovery.recordAvailable(candidate) }
            #expect(discovery.machines == [direct])
        }
    }

    @Test func newDestinationSupersedesAnInFlightConnection() async throws {
        let server = try PairServer()
        defer { server.listener.cancel() }
        let base = try await server.start()
        let setup = BridgeSetup(saved: BridgeSettings.defaultURL)
        setup.remote = true
        await setup.connect(machine, pair: { _, label in
            let paired = try await BridgeClient.pairViaTailscale(base: base, label: label)
            setup.destinationChanged("https://office.example.com") { current in
                #expect(!current.checking && current.connecting == nil)
                #expect(current.address == "https://office.example.com")
                current.connected = true
            }
            #expect(!setup.connected)
            return paired
        }, save: { _, _ in Issue.record("Outdated pairing was saved") })
        #expect(setup.saved == "https://office.example.com")
        #expect(setup.connectedHost == "office.example.com" && !setup.checking)
    }

    @Test func manualEntryFollowsDiscoveryAndKeepsExplicitChoices() async {
        let setup = BridgeSetup(saved: BridgeSettings.defaultURL)
        setup.remote = true
        #expect(setup.manualExpanded)
        setup.discovery.recordAvailable(machine)
        #expect(!setup.manualExpanded)
        setup.manualExpanded = true
        setup.discovery.machines = []
        setup.discovery.recordAvailable(machine)
        #expect(setup.manualExpanded)
        for peer in [NearbyMachine(address: machine.address, network: "Tailscale"),
                     NearbyMachine(address: machine.address, network: "Nearby", supportsTailscalePair: true)] {
            setup.manualExpanded = false
            setup.token = UUID().uuidString
            setup.useToken = true
            await setup.connect(peer, pair: { _, _ in
                Issue.record("Unexpected automatic pairing")
                throw BridgeError.rejected
            }, save: { _, _ in Issue.record("Unexpected save") })
            #expect(setup.manualExpanded && setup.address == machine.address.absoluteString)
            #expect(!setup.useToken && setup.token.isEmpty)
        }
    }
}
