import Foundation
import Testing
@testable import FoveoKit

private let pinned = "abcdefghijklmnopabcdefghijklmnop"
private let other = "ponmlkjihgfedcbaponmlkjihgfedcba"

@Suite struct HubAccessTests {
    private func pair(_ fixture: HandsFixture) async throws -> String {
        let minted = try await fixture.http("POST", "/pair/code", body: [:])
        let redeemed = try await fixture.http("POST", "/pair/redeem", token: .some(nil), body: ["code": minted.json.string("code")])
        #expect(redeemed.status == 200)
        return redeemed.json.string("token")
    }

    private func devicesFile(_ fixture: HandsFixture) throws -> (text: String, mode: Int) {
        let file = fixture.directory.appendingPathComponent("devices.json")
        let mode = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int)
        return (try String(contentsOf: file, encoding: .utf8), mode)
    }

    @Test func pairingIssuesAScopedDeviceTokenAndNeverTheMasterToken() async throws {
        let fixture = try await HandsFixture()
        defer { fixture.hub.stop() }
        let token = try await pair(fixture)
        #expect(token != fixture.master)
        #expect(token.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil)

        // Only a hash is on disk, in the same file and shape the Node hub uses, readable by the owner alone.
        let (text, mode) = try devicesFile(fixture)
        #expect(!text.contains(token) && !text.contains(fixture.master))
        #expect(text.contains(HubDevices.hash(token)))
        #expect(mode == 0o600)
        let records = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [JSONObject])
        #expect(records.count == 1)
        #expect(records[0]["scopes"] as? [String] == ["eyes"])
        #expect(!records[0].string("id").isEmpty && !records[0].string("createdAt").isEmpty)

        // The nonce path used by the browser extension gets its own token too.
        let nonce = try await fixture.http("POST", "/pair/create", body: [:]).json.string("nonce")
        let browser = try await fixture.http("POST", "/pair/redeem", token: .some(nil), origin: "chrome-extension://example",
                                             body: ["nonce": nonce])
        #expect(browser.status == 200 && browser.json.string("token") != fixture.master)
        #expect(browser.json.string("token") != token)
    }

    @Test(.timeLimit(.minutes(1))) func theNodeHubAcceptsATokenTheSwiftHubIssued() async throws {
        let fixture = try await HandsFixture(serving: false)
        defer { fixture.hub.stop() }
        let token = try await pair(fixture)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", DevApp.root.appendingPathComponent("scripts/test-device-tokens.mjs").path, token]
        process.environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin",
                               "FOVEO_DIR": fixture.directory.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        // Node revoked it in the shared file, so the Swift hub stops accepting it too.
        #expect(try await fixture.http("GET", "/health", token: .some(token)).status == 401)
    }

    @Test func aDeviceTokenWorksOnEyesRoutesAndIsRefusedWhereItShouldBe() async throws {
        let fixture = try await HandsFixture()
        defer { fixture.hub.stop() }
        let token = try await pair(fixture)
        let device: String?? = .some(token)

        for path in ["/health", "/batches", "/pins", "/targets"] {
            #expect(try await fixture.http("GET", path, token: device).status == 200, "\(path)")
        }
        #expect(try await fixture.http("POST", "/pair/create", token: device, body: [:]).status == 201)
        let mcp = try await fixture.http("POST", "/mcp", token: device, body: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        #expect(mcp.status == 200)

        // Valid but not enough: 403, never the 401 of a stranger.
        #expect(try await fixture.http("POST", "/pair/code", token: device, body: [:]).status == 403)
        #expect(try await fixture.http("GET", "/devices", token: device).status == 403)
        #expect(try await fixture.http("POST", "/v1/hands/tokens", token: device, body: [:]).status == 403)
        #expect(try await fixture.http("GET", "/v1/hands/status", token: device).status == 403)
        #expect(try await fixture.http("POST", "/v1/hands/plans", token: device, body: [:]).status == 403)
        #expect(try await fixture.http("POST", "/v1/hands/decisions/d_0123456789ab", token: device, body: [:]).status == 403)
        #expect(try await fixture.http("GET", "/v1/hands/executor/poll", token: device).status == 403)
        #expect(try await fixture.http("GET", "/v1/hands/events", token: device).status == 403)

        // A stranger is a 401, with or without a token, and a wrong hash does not match.
        #expect(try await fixture.http("GET", "/health", token: .some(nil)).status == 401)
        #expect(try await fixture.http("GET", "/health", token: .some(String(repeating: "a", count: 64))).status == 401)
        #expect(try await fixture.http("GET", "/health", token: .some("short")).status == 401)

        // Existing paired devices hold the master token and keep full access.
        #expect(try await fixture.http("GET", "/health").status == 200)
        #expect(try await fixture.http("POST", "/pair/code", body: [:]).status == 200)
        #expect(try await fixture.http("GET", "/devices").status == 200)
    }

    @Test func devicesWithoutScopesKeepTheEyesRoutesAndNothingElse() async throws {
        let fixture = try await HandsFixture()
        defer { fixture.hub.stop() }
        // As the Node hub writes it: no scopes field.
        let token = try randomHex(32)
        let record: JSONObject = ["id": "node-device", "label": "Phone", "tokenHash": HubDevices.hash(token),
                                  "createdAt": "2026-01-01T00:00:00.000Z", "lastUsedAt": NSNull()]
        try JSONSerialization.data(withJSONObject: [record]).write(to: fixture.directory.appendingPathComponent("devices.json"))
        #expect(try await fixture.http("GET", "/health", token: .some(token)).status == 200)
        #expect(try await fixture.http("POST", "/pair/code", token: .some(token), body: [:]).status == 403)
        #expect(try await fixture.http("GET", "/v1/hands/status", token: .some(token)).status == 403)
        // Node's own bookkeeping field survives.
        #expect(try await eventually { (try? devicesFile(fixture).text.contains("\"Phone\"")) == true })
    }

    @Test func scopesGateEachHandsRouteAndNoPairedScopeEscalates() async throws {
        let fixture = try await HandsFixture()
        defer { fixture.hub.stop() }
        let devices = HubDevices(store: fixture.hub.store)
        let runner = try devices.issue(label: "Agent", scopes: [.eyes, .handsRead, .handsRun]).token
        let executor = try devices.issue(label: "Extension", scopes: [.handsExecutor]).token
        let decider = try devices.issue(label: "Approver", scopes: [.handsDecide]).token

        let stop = "/v1/hands/plans/p_0123456789ab/stop"
        #expect(try await fixture.http("GET", "/v1/hands/status", token: .some(runner)).status == 200)
        #expect(try await fixture.http("POST", stop, token: .some(runner), body: [:]).status == 200)
        #expect(try await fixture.http("POST", "/v1/hands/decisions/d_0123456789ab", token: .some(runner), body: [:]).status == 403)
        #expect(try await fixture.http("POST", "/v1/hands/executor/result", token: .some(runner), body: [:]).status == 403)
        #expect(try await fixture.http("POST", "/v1/hands/tokens", token: .some(runner), body: [:]).status == 403)

        #expect(try await fixture.http("POST", "/v1/hands/executor/result", token: .some(executor), body: [:]).status == 200)
        #expect(try await fixture.http("POST", "/v1/hands/decisions/d_0123456789ab", token: .some(executor), body: [:]).status == 403)
        #expect(try await fixture.http("POST", stop, token: .some(executor), body: [:]).status == 403)
        #expect(try await fixture.http("GET", "/health", token: .some(executor)).status == 403)

        #expect(try await fixture.http("POST", "/v1/hands/decisions/d_0123456789ab", token: .some(decider), body: [:]).status == 200)
        #expect(try await fixture.http("GET", "/v1/hands/status", token: .some(decider)).status == 403)
        #expect(try await fixture.http("POST", "/v1/hands/tokens", token: .some(decider), body: [:]).status == 403)

        // Pairing grants Eyes and nothing else, so a paired device can never reach decide or the executor.
        #expect(HubDevices.pairingScopes == [.eyes])
        // An MCP session is capped to read and run whatever token it connected with.
        for caller in [HubPrincipal.admin, HubPrincipal(kind: .device, id: "d", scopes: Set(HubScope.allCases))] {
            let session = caller.forMCPSession
            #expect(session.kind == .device)
            #expect(session.scopes == [.eyes, .handsRead, .handsRun])
            #expect(!session.permits(.admin) && !session.permits(.anyOf([.handsDecide])) && !session.permits(.anyOf([.handsExecutor])))
        }
    }

    @Test func revokingADeviceEndsItsAccess() async throws {
        let fixture = try await HandsFixture(serving: false)
        defer { fixture.hub.stop() }
        let token = try await pair(fixture)
        #expect(try await fixture.http("GET", "/health", token: .some(token)).status == 200)
        let listed = try await fixture.http("GET", "/devices")
        let device = try #require((listed.json["devices"] as? [JSONObject])?.first)
        #expect(device["tokenHash"] == nil)
        #expect(try await fixture.http("DELETE", "/devices/" + device.string("id"), token: .some(token)).status == 403)
        #expect(try await fixture.http("DELETE", "/devices/" + device.string("id")).status == 200)
        #expect(try await fixture.http("GET", "/health", token: .some(token)).status == 401)
        #expect(try await fixture.http("DELETE", "/devices/" + device.string("id")).status == 404)
    }

    @Test func handsRoutesAnswerNotFoundUntilSomethingServesThem() async throws {
        let fixture = try await HandsFixture(serving: false)
        defer { fixture.hub.stop() }
        #expect(try await fixture.http("GET", "/v1/hands/status").status == 404)
        #expect(try await fixture.http("GET", "/v1/hands/status", token: .some(nil)).status == 401)
    }

    @Test func aCorruptDeviceStoreIsReportedNeverOverwritten() async throws {
        let fixture = try await HandsFixture(serving: false)
        defer { fixture.hub.stop() }
        let file = fixture.directory.appendingPathComponent("devices.json")
        try Data("not json".utf8).write(to: file)
        #expect(try await fixture.http("GET", "/health", token: .some(String(repeating: "b", count: 64))).status == 401)
        #expect(throws: (any Error).self) { try HubDevices(store: fixture.hub.store).issue(label: "x", scopes: [.eyes]) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "not json")
        #expect(try await fixture.http("GET", "/health").status == 200)
    }

    @Test func theRouteTableDeniesWhatItDoesNotName() {
        func need(_ method: String, _ path: String) -> HubRequirement { HubAccess.requirement(method: method, path: path) }
        #expect(need("GET", "/health") == .anyOf([.eyes]))
        #expect(need("POST", "/mcp") == .anyOf([.eyes]))
        #expect(need("POST", "/pair/code") == .admin)
        #expect(need("GET", "/v1/hands/status") == .anyOf([.handsRead]))
        #expect(need("POST", "/v1/hands/plans") == .anyOf([.handsRun]))
        #expect(need("GET", "/v1/hands/plans/p_0123456789ab") == .anyOf([.handsRun, .handsRead]))
        #expect(need("POST", "/v1/hands/plans/p_0123456789ab/stop") == .anyOf([.handsRun]))
        #expect(need("POST", "/v1/hands/decisions/d_0123456789ab") == .anyOf([.handsDecide]))
        #expect(need("GET", "/v1/hands/events") == .anyOf([.handsRead, .handsDecide]))
        #expect(need("GET", "/v1/hands/executor/poll") == .anyOf([.handsExecutor]))
        #expect(need("POST", "/v1/hands/executor/result") == .anyOf([.handsExecutor]))
        #expect(need("POST", "/v1/hands/tokens") == .admin)
        #expect(need("DELETE", "/v1/hands/plans/p_0123456789ab") == .admin)
        #expect(need("GET", "/v1/hands/something-new") == .admin)
        #expect(need("GET", "/v1/hands") == .admin)
    }

    // MARK: Origin

    private func pin(_ fixture: HandsFixture, _ id: String?) throws {
        let policy: JSONObject = id.map { ["enabled": true, "pinnedExtensionId": $0] } ?? ["enabled": true]
        try JSONSerialization.data(withJSONObject: policy).write(to: fixture.directory.appendingPathComponent("hands.json"))
    }

    @Test func theOriginHelperAcceptsOnlyTheExactPinnedExtensionOnExecutorRoutes() {
        let poll = "/v1/hands/executor/poll"
        #expect(HandsOrigin.allows(origin: "chrome-extension://\(pinned)", path: poll, pinnedExtensionID: pinned))
        #expect(HandsOrigin.allows(origin: "chrome-extension://\(pinned)", path: "/v1/hands/executor/result", pinnedExtensionID: pinned))
        #expect(!HandsOrigin.allows(origin: "chrome-extension://\(other)", path: poll, pinnedExtensionID: pinned))
        #expect(!HandsOrigin.allows(origin: "chrome-extension://\(pinned)x", path: poll, pinnedExtensionID: pinned))
        #expect(!HandsOrigin.allows(origin: "chrome-extension://\(pinned)/", path: poll, pinnedExtensionID: pinned))
        #expect(!HandsOrigin.allows(origin: "chrome-extension://\(pinned.uppercased())", path: poll, pinnedExtensionID: pinned))
        #expect(!HandsOrigin.allows(origin: "moz-extension://\(pinned)", path: poll, pinnedExtensionID: pinned))
        #expect(!HandsOrigin.allows(origin: "https://example.org", path: poll, pinnedExtensionID: pinned))
        #expect(!HandsOrigin.allows(origin: "null", path: poll, pinnedExtensionID: pinned))
        #expect(!HandsOrigin.allows(origin: "", path: poll, pinnedExtensionID: pinned))
        #expect(!HandsOrigin.allows(origin: "http://127.0.0.1:47832", path: poll, pinnedExtensionID: pinned))
        // Nothing pinned means no extension at all.
        #expect(!HandsOrigin.allows(origin: "chrome-extension://\(pinned)", path: poll, pinnedExtensionID: nil))
        // The pinned extension is still a browser: it never reaches the driver routes.
        for path in ["/v1/hands/status", "/v1/hands/look", "/v1/hands/plans", "/v1/hands/events", "/v1/hands/tokens",
                     "/v1/hands/decisions/d_0123456789ab", "/v1/hands/plans/p_0123456789ab/stop", "/v1/hands/executorx/poll"] {
            #expect(!HandsOrigin.allows(origin: "chrome-extension://\(pinned)", path: path, pinnedExtensionID: pinned), "\(path)")
        }
        #expect(HandsOrigin.isHandsPath("/v1/hands") && HandsOrigin.isHandsPath("/v1/hands/x"))
        #expect(!HandsOrigin.isHandsPath("/v1/handsx") && !HandsOrigin.isHandsPath("/health"))
    }

    @Test func thePinnedIdComesOnlyFromAWellFormedPolicyFile() throws {
        let folder = try TempFolder()
        let file = folder.url.appendingPathComponent("hands.json")
        #expect(HandsOrigin.pinnedExtensionID(in: folder.url) == nil)
        for text in ["not json", "[]", "{}", "{\"pinnedExtensionId\": 5}", "{\"pinnedExtensionId\": \"short\"}",
                     "{\"pinnedExtensionId\": \"\(pinned.uppercased())\"}", "{\"pinnedExtensionId\": \"\(pinned)0\"}",
                     "{\"pinnedExtensionId\": \"\(pinned.replacingOccurrences(of: "a", with: "z"))\"}"] {
            try Data(text.utf8).write(to: file)
            #expect(HandsOrigin.pinnedExtensionID(in: folder.url) == nil, "\(text)")
        }
        try Data("{\"enabled\": true, \"pinnedExtensionId\": \"\(pinned)\"}".utf8).write(to: file)
        #expect(HandsOrigin.pinnedExtensionID(in: folder.url) == pinned)
    }

    @Test func handsRoutesRefuseBrowsersExceptThePinnedExtensionOnTheExecutorChannel() async throws {
        let fixture = try await HandsFixture()
        defer { fixture.hub.stop() }
        try pin(fixture, pinned)
        let pinnedOrigin = "chrome-extension://\(pinned)"

        // Arbitrary origins and other extensions are refused before the token is even looked at.
        for origin in ["https://example.org", "http://localhost:1", "null", "chrome-extension://\(other)",
                       "moz-extension://\(pinned)", fixture.url.absoluteString] {
            #expect(try await fixture.http("POST", "/v1/hands/executor/result", origin: origin, body: [:]).status == 403, Comment(rawValue: origin))
            #expect(try await fixture.http("POST", "/v1/hands/executor/result", token: .some(nil), origin: origin, body: [:]).status == 403, Comment(rawValue: origin))
            #expect(try await fixture.http("GET", "/v1/hands/status", origin: origin).status == 403, Comment(rawValue: origin))
        }
        // Even the pinned extension is refused on every route that is not the executor channel.
        for (method, path) in [("GET", "/v1/hands/status"), ("POST", "/v1/hands/plans"), ("GET", "/v1/hands/events"),
                               ("POST", "/v1/hands/decisions/d_0123456789ab"), ("POST", "/v1/hands/tokens")] {
            #expect(try await fixture.http(method, path, origin: pinnedOrigin, body: method == "POST" ? [:] : nil).status == 403, Comment(rawValue: path))
        }
        // The pinned extension is accepted on the executor channel, with CORS for exactly that origin.
        let accepted = try await fixture.http("POST", "/v1/hands/executor/result", origin: pinnedOrigin, body: [:])
        #expect(accepted.status == 200)
        #expect(accepted.headers["access-control-allow-origin"] == pinnedOrigin)
        let preflight = try await fixture.http("OPTIONS", "/v1/hands/executor/poll", token: .some(nil), origin: pinnedOrigin)
        #expect(preflight.status == 204 && preflight.headers["access-control-allow-origin"] == pinnedOrigin)
        #expect(try await fixture.http("OPTIONS", "/v1/hands/executor/poll", token: .some(nil), origin: "chrome-extension://\(other)").status == 403)
        // It still needs a token, and a scope.
        #expect(try await fixture.http("POST", "/v1/hands/executor/result", token: .some(nil), origin: pinnedOrigin, body: [:]).status == 401)
        let eyesOnly = try await pair(fixture)
        #expect(try await fixture.http("POST", "/v1/hands/executor/result", token: .some(eyesOnly), origin: pinnedOrigin, body: [:]).status == 403)
        // No origin at all (the CLI, an MCP client) is unaffected.
        #expect(try await fixture.http("GET", "/v1/hands/status").status == 200)
    }

    @Test func withNothingPinnedNoExtensionReachesTheExecutorChannel() async throws {
        let fixture = try await HandsFixture()
        defer { fixture.hub.stop() }
        let origin = "chrome-extension://\(pinned)"
        #expect(try await fixture.http("POST", "/v1/hands/executor/result", origin: origin, body: [:]).status == 403)
        try pin(fixture, nil)
        #expect(try await fixture.http("POST", "/v1/hands/executor/result", origin: origin, body: [:]).status == 403)
        try pin(fixture, "not-a-chrome-id")
        #expect(try await fixture.http("POST", "/v1/hands/executor/result", origin: origin, body: [:]).status == 403)
        try pin(fixture, pinned)
        #expect(try await fixture.http("POST", "/v1/hands/executor/result", origin: origin, body: [:]).status == 200)
    }

    @Test func eyesBrowserRoutesKeepAcceptingAnyExtensionAsBefore() async throws {
        let fixture = try await HandsFixture()
        defer { fixture.hub.stop() }
        try pin(fixture, pinned)
        for origin in ["chrome-extension://example", "chrome-extension://\(other)", "moz-extension://abc-123"] {
            #expect(try await fixture.http("GET", "/health", origin: origin).status == 200, Comment(rawValue: origin))
            #expect(try await fixture.http("GET", "/pins", origin: origin).status == 200, Comment(rawValue: origin))
        }
        #expect(try await fixture.http("GET", "/health", origin: "https://example.org").status == 403)
    }
}
