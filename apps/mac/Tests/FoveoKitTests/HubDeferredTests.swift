import Foundation
import Testing
@testable import FoveoKit

/// A blocking TCP client for the tests: real sockets against the real loopback listener,
/// so a parked or streaming connection is observed exactly as another process would see it.
final class RawClient: @unchecked Sendable {
    let fd: Int32
    private var buffer = Data()
    // Blocking reads run here, never on Swift's small cooperative pool, so they cannot starve other async tests.
    private static let io = DispatchQueue(label: "foveo.tests.raw-client", attributes: .concurrent)

    private func blocking<T: Sendable>(_ work: @escaping @Sendable (RawClient) -> T) async -> T {
        await withCheckedContinuation { continuation in
            Self.io.async { continuation.resume(returning: work(self)) }
        }
    }

    init(port: UInt16, receiveBuffer: Int32? = nil) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        if var size = receiveBuffer { setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size)) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else { close(fd); throw POSIXError(.ECONNREFUSED) }
    }

    deinit { close(fd) }

    func send(_ text: String) {
        let bytes = Array(text.utf8)
        _ = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, bytes.count, 0) }
    }

    /// New bytes, an empty Data at end of stream, or nil if nothing arrived in time.
    func read(timeout: TimeInterval) async -> Data? { await blocking { $0.readNow(timeout: timeout) } }

    private func readNow(timeout: TimeInterval) -> Data? {
        var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&poller, 1, Int32(timeout * 1000)) > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        let count = recv(fd, &bytes, bytes.count, 0)
        return count > 0 ? Data(bytes[..<count]) : Data()
    }

    /// Reads until the text appears, the stream ends or time runs out. Returns what was read, through the text.
    func read(until marker: String, timeout: TimeInterval = 3) async -> String {
        await blocking { $0.readNow(until: marker, timeout: timeout) }
    }

    private func readNow(until marker: String, timeout: TimeInterval) -> String {
        let needle = Data(marker.utf8)
        let end = Date().addingTimeInterval(timeout)
        var from = buffer.startIndex
        while true {
            if let found = buffer.range(of: needle, in: from..<buffer.endIndex) {
                let text = String(decoding: buffer[..<found.upperBound], as: UTF8.self)
                buffer = Data(buffer[found.upperBound...])
                return text
            }
            from = max(buffer.startIndex, buffer.endIndex - needle.count + 1)
            guard Date() < end, let chunk = readNow(timeout: max(0.01, end.timeIntervalSinceNow)), !chunk.isEmpty else { break }
            buffer.append(chunk)
        }
        defer { buffer = Data() }
        return String(decoding: buffer, as: UTF8.self)
    }

    /// True once the server has closed its end.
    func sawEnd(timeout: TimeInterval = 3) async -> Bool { await blocking { $0.sawEndNow(timeout: timeout) } }

    private func sawEndNow(timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            guard let chunk = readNow(timeout: max(0.01, end.timeIntervalSinceNow)) else { continue }
            if chunk.isEmpty { return true }
        }
        return false
    }
}

/// Stands in for Hands: a long poll that parks, a stop that completes it, and an event stream.
final class TestHands: HubRouteProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var _parked = [HubParkedRequest]()
    private var _streams = [HubEventStream]()
    private var _ends = [HubEnd]()
    var parkSeconds: TimeInterval = 25

    var parked: [HubParkedRequest] { lock.withLock { _parked } }
    var streams: [HubEventStream] { lock.withLock { _streams } }
    var ends: [HubEnd] { lock.withLock { _ends } }

    func respond(to request: HubRequest, principal: HubPrincipal) throws -> HubOutcome {
        let path = request.url.path
        switch (request.method, path) {
        case ("GET", "/v1/hands/executor/poll"):
            return .parked(timeout: parkSeconds, timeoutResponse: HubResponse(status: 204)) { [self] request in
                request.onEnd = { [self] end in lock.withLock { _ends.append(end) } }
                lock.withLock { _parked.append(request) }
            }
        case ("POST", _) where path.hasSuffix("/stop"):
            let waiting = lock.withLock { _parked }
            for request in waiting { request.complete(try .json(["kind": "stop"])) }
            return .response(try .json(["ok": true, "stopped": true]))
        case ("GET", "/v1/hands/events"):
            return .stream { [self] stream in
                stream.onEnd = { [self] end in lock.withLock { _ends.append(end) } }
                lock.withLock { _streams.append(stream) }
            }
        default:
            return .response(try .json(["ok": true, "path": path, "scopes": principal.scopes.map(\.rawValue).sorted()]))
        }
    }
}

struct Reply {
    let status: Int
    let headers: [String: String]
    let json: JSONObject
}

struct HandsFixture {
    let folder: TempFolder
    let hub: LocalHub
    let url: URL
    let master: String
    let provider: TestHands?

    var port: UInt16 { UInt16(url.port ?? 0) }
    var directory: URL { hub.store.directory }

    init(limits: HubLimits = .standard, serving: Bool = true) async throws {
        await MainActor.run { Outside.makeInert() }
        folder = try TempFolder()
        hub = LocalHub(directory: folder.url.appendingPathComponent(".foveo"), limits: limits)
        provider = serving ? TestHands() : nil
        if let provider { hub.install(provider) }
        url = try await hub.start()
        master = try hub.store.prepare()
    }

    /// `token` defaults to the master token. Pass `.some(nil)` to send none.
    func http(_ method: String, _ path: String, token: String?? = nil, origin: String? = nil,
              body: JSONObject? = nil) async throws -> Reply {
        var request = URLRequest(url: URL(string: url.absoluteString + path)!, timeoutInterval: 10)
        request.httpMethod = method
        if let sent: String = token == nil ? master : token! { request.setValue(sent, forHTTPHeaderField: "X-Foveo-Token") }
        if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await BridgeClient.session.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        var headers = [String: String]()
        for (key, value) in http.allHeaderFields { headers["\(key)".lowercased()] = "\(value)" }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject ?? [:]
        return Reply(status: http.statusCode, headers: headers, json: json)
    }

    func request(_ method: String, _ path: String, token: String? = nil, body: String = "") -> String {
        var lines = ["\(method) \(path) HTTP/1.1", "Host: 127.0.0.1:\(port)"]
        lines.append("X-Foveo-Token: \(token ?? master)")
        if !body.isEmpty { lines.append("Content-Length: \(body.utf8.count)") }
        return lines.joined(separator: "\r\n") + "\r\n\r\n" + body
    }

    func client(receiveBuffer: Int32? = nil) throws -> RawClient { try RawClient(port: port, receiveBuffer: receiveBuffer) }
}

/// The answer and how long it took.
func timed<T>(_ work: () async throws -> T) async rethrows -> (T, Duration) {
    let start = ContinuousClock.now
    let value = try await work()
    return (value, ContinuousClock.now - start)
}

func eventually(_ seconds: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@Suite struct HubDeferredTests {
    @Test(.timeLimit(.minutes(1))) func aParkedLongPollNeverBlocksHealthOrStop() async throws {
        let fixture = try await HandsFixture()
        defer { fixture.hub.stop() }
        let provider = try #require(fixture.provider)
        #expect(provider.parkSeconds == 25)

        let poll = try fixture.client()
        poll.send(fixture.request("GET", "/v1/hands/executor/poll"))
        #expect(await eventually { provider.parked.count == 1 })
        _ = try await fixture.http("GET", "/health")  // warm the client's own connection

        // A hub blocked by the parked poll would take the full 25 seconds. A shared CI runner can stall
        // any one call, so the 100ms bound is on the best of several and every call must stay far under a park.
        var healthTimes = [Duration]()
        for _ in 0..<10 {
            let (reply, elapsed) = try await timed { try await fixture.http("GET", "/health") }
            #expect(reply.status == 200)
            healthTimes.append(elapsed)
        }
        var stopTimes = [Duration]()
        for _ in 0..<3 {
            let (stop, elapsed) = try await timed { try await fixture.http("POST", "/v1/hands/plans/p_0123456789ab/stop", body: [:]) }
            #expect(stop.status == 200 && stop.json["stopped"] as? Bool == true)
            stopTimes.append(elapsed)
        }
        #expect(healthTimes.min()! < .milliseconds(100) && healthTimes.max()! < .seconds(2), "health took \(healthTimes) with a poll parked")
        #expect(stopTimes.min()! < .milliseconds(100) && stopTimes.max()! < .seconds(2), "stop took \(stopTimes) with a poll parked")

        // The stop is what finished the parked poll, and it is the poll's answer.
        let answer = await poll.read(until: "\"kind\":\"stop\"")
        #expect(answer.hasPrefix("HTTP/1.1 200") && answer.hasSuffix("\"kind\":\"stop\""))
        #expect(await eventually { provider.ends == [.completed] })
    }

    @Test(.timeLimit(.minutes(1))) func aParkedPollEndsWhenItsTimeoutPasses() async throws {
        // The route asks to park for 25 seconds. The hub's own ceiling wins.
        let fixture = try await HandsFixture(limits: HubLimits(maxPark: 0.5))
        defer { fixture.hub.stop() }
        let provider = try #require(fixture.provider)
        let poll = try fixture.client()
        let started = ContinuousClock.now
        poll.send(fixture.request("GET", "/v1/hands/executor/poll"))
        let answer = await poll.read(until: "\r\n\r\n")
        #expect(answer.hasPrefix("HTTP/1.1 204"))
        #expect(ContinuousClock.now - started < .seconds(3))
        #expect(await eventually { provider.ends == [.timedOut] })
        #expect(await poll.sawEnd())
    }

    @Test(.timeLimit(.minutes(1))) func aParkedPollThatDisconnectsIsForgotten() async throws {
        let fixture = try await HandsFixture()
        defer { fixture.hub.stop() }
        let provider = try #require(fixture.provider)
        do {
            let poll = try fixture.client()
            poll.send(fixture.request("GET", "/v1/hands/executor/poll"))
            #expect(await eventually { provider.parked.count == 1 })
        }
        #expect(await eventually { provider.ends == [.disconnected] })
        // Completing it late is harmless.
        provider.parked.first?.complete(try .json(["late": true]))
        #expect(try await fixture.http("GET", "/health").status == 200)
    }

    @Test(.timeLimit(.minutes(1))) func parkedAndStreamingConnectionsAreCountedApartFromOrdinaryOnes() async throws {
        let fixture = try await HandsFixture(limits: HubLimits(shortConnections: 2, longLived: 3))
        defer { fixture.hub.stop() }
        let provider = try #require(fixture.provider)
        var held = [RawClient]()
        for _ in 0..<3 {
            let poll = try fixture.client()
            poll.send(fixture.request("GET", "/v1/hands/executor/poll"))
            held.append(poll)
            // One at a time: until a request is read, its connection still counts as an ordinary one.
            #expect(await eventually { provider.parked.count == held.count })
        }
        // Three parked connections do not use up the two ordinary ones.
        for _ in 0..<4 { #expect(try await fixture.http("GET", "/health").status == 200) }
        // The next long-lived one is refused rather than crowding anything out.
        let extra = try fixture.client()
        extra.send(fixture.request("GET", "/v1/hands/events"))
        #expect(await extra.read(until: "\r\n\r\n").hasPrefix("HTTP/1.1 503"))
        #expect(try await fixture.http("GET", "/health").status == 200)
        // A freed slot is reusable.
        provider.parked.first?.complete(HubResponse(status: 204))
        #expect(await eventually { provider.ends.contains(.completed) })
        let again = try fixture.client()
        again.send(fixture.request("GET", "/v1/hands/events"))
        #expect(await again.read(until: "\r\n\r\n").contains("text/event-stream"))
        withExtendedLifetime(held) {}
    }

    @Test(.timeLimit(.minutes(1))) func anEventStreamDeliversChunksAcrossTimeAndEndsCleanly() async throws {
        let fixture = try await HandsFixture()
        defer { fixture.hub.stop() }
        let provider = try #require(fixture.provider)
        let reader = try fixture.client()
        reader.send(fixture.request("GET", "/v1/hands/events"))
        let head = await reader.read(until: "\r\n\r\n")
        #expect(head.hasPrefix("HTTP/1.1 200"))
        #expect(head.contains("Content-Type: text/event-stream"))
        #expect(!head.contains("Content-Length"))
        #expect(await eventually { provider.streams.count == 1 })
        let stream = try #require(provider.streams.first)

        // The stream is exempt from the ordinary 30 second cap and does not hold up other requests.
        #expect(try await fixture.http("GET", "/health").status == 200)
        #expect(stream.send(event: "plan.started", data: "one", id: "1"))
        #expect(await reader.read(until: "data: one\n\n") == "id: 1\nevent: plan.started\ndata: one\n\n")
        #expect(await reader.read(timeout: 0.2) == nil, "nothing more should arrive until the next event")
        try await Task.sleep(for: .milliseconds(300))
        #expect(stream.send(data: "two\nlines", id: "2"))
        #expect(await reader.read(until: "data: lines\n\n") == "id: 2\ndata: two\ndata: lines\n\n")
        #expect(try await fixture.http("GET", "/health").status == 200)

        stream.close()
        #expect(await reader.sawEnd())
        #expect(await eventually { provider.ends == [.completed] })
        #expect(!stream.send(data: "after"))
    }

    @Test(.timeLimit(.minutes(1))) func aStreamClientThatDisconnectsIsDroppedCleanly() async throws {
        let fixture = try await HandsFixture()
        defer { fixture.hub.stop() }
        let provider = try #require(fixture.provider)
        do {
            let reader = try fixture.client()
            reader.send(fixture.request("GET", "/v1/hands/events"))
            _ = await reader.read(until: "\r\n\r\n")
            #expect(await eventually { provider.streams.count == 1 })
        }
        #expect(await eventually { provider.ends == [.disconnected] })
        let stream = try #require(provider.streams.first)
        #expect(await eventually { !stream.send(data: "gone") })
        #expect(try await fixture.http("GET", "/health").status == 200)
    }

    @Test(.timeLimit(.minutes(1))) func aStreamThatCannotKeepUpIsDroppedWithoutTouchingAnythingElse() async throws {
        let fixture = try await HandsFixture(limits: HubLimits(streamPendingBytes: 256 * 1024))
        defer { fixture.hub.stop() }
        let provider = try #require(fixture.provider)

        let healthy = try fixture.client()
        healthy.send(fixture.request("GET", "/v1/hands/events"))
        _ = await healthy.read(until: "\r\n\r\n")
        let stalled = try fixture.client(receiveBuffer: 2048)
        stalled.send(fixture.request("GET", "/v1/hands/events"))
        #expect(await eventually { provider.streams.count == 2 })
        // The stalled reader never reads again. The healthy one keeps up.
        let received = Task.detached { await healthy.read(until: "healthy-marker", timeout: 20).contains("healthy-marker") }

        let payload = String(repeating: "x", count: 16 * 1024)
        var times = [Duration]()
        var dropped = false
        for _ in 0..<600 {
            for stream in provider.streams { if !stream.send(data: payload) { dropped = true } }
            let (reply, elapsed) = try await timed { try await fixture.http("GET", "/health") }
            #expect(reply.status == 200)
            times.append(elapsed)
            if dropped { break }
        }
        #expect(dropped, "a reader that never reads must be dropped")
        // Best of several under 100ms, none anywhere near a stall: a loaded shared runner can delay one call.
        #expect(times.min()! < .milliseconds(100) && times.max()! < .seconds(2), "a slow stream held up /health: \(times.max()!)")
        #expect(await eventually { provider.ends == [.slowReader] })
        let survivors = provider.streams.filter(\.isOpen)
        #expect(survivors.count == 1)
        for stream in survivors { #expect(stream.send(data: "healthy-marker")) }
        #expect(await received.value)
        #expect(try await fixture.http("POST", "/v1/hands/plans/p_0123456789ab/stop", body: [:]).status == 200)
        withExtendedLifetime(stalled) {}
    }

    @Test(.timeLimit(.minutes(1))) func aReaderThatStopsReadingIsDroppedAfterTheStallWindow() async throws {
        // Queued bytes stay under the byte cap, so only the stall timer can catch this reader.
        let fixture = try await HandsFixture(limits: HubLimits(streamPendingBytes: 256 * 1024 * 1024, streamStall: 0.6, streamTick: 0.1))
        defer { fixture.hub.stop() }
        let provider = try #require(fixture.provider)
        let stalled = try fixture.client(receiveBuffer: 2048)
        stalled.send(fixture.request("GET", "/v1/hands/events"))
        #expect(await eventually { provider.streams.count == 1 })
        let stream = try #require(provider.streams.first)
        let payload = String(repeating: "y", count: 32 * 1024)
        for _ in 0..<200 where !stream.send(data: payload) { break }
        #expect(await eventually(6) { provider.ends == [.slowReader] })
        #expect(!stream.isOpen)
        #expect(try await fixture.http("GET", "/health").status == 200)
        withExtendedLifetime(stalled) {}
    }

    @Test(.timeLimit(.minutes(1))) func anIdleStreamIsKeptAlive() async throws {
        let fixture = try await HandsFixture(limits: HubLimits(streamKeepalive: 0.3, streamTick: 0.1))
        defer { fixture.hub.stop() }
        let reader = try fixture.client()
        reader.send(fixture.request("GET", "/v1/hands/events"))
        _ = await reader.read(until: "\r\n\r\n")
        #expect(await reader.read(until: ": keepalive\n\n", timeout: 3) == ": keepalive\n\n")
    }

    @Test(.timeLimit(.minutes(1))) func stoppingTheHubEndsParkedAndStreamingConnections() async throws {
        let fixture = try await HandsFixture()
        let provider = try #require(fixture.provider)
        let poll = try fixture.client()
        poll.send(fixture.request("GET", "/v1/hands/executor/poll"))
        let events = try fixture.client()
        events.send(fixture.request("GET", "/v1/hands/events"))
        #expect(await eventually { provider.parked.count == 1 && provider.streams.count == 1 })
        fixture.hub.stop()
        #expect(provider.ends == [.shutdown, .shutdown])
        let pollEnded = await poll.sawEnd()
        let eventsEnded = await events.sawEnd()
        #expect(pollEnded && eventsEnded)
    }

    @Test func ordinaryRequestsStillCloseAfterOneAnswerAndKeepTheirHeaders() async throws {
        let fixture = try await HandsFixture(serving: false)
        defer { fixture.hub.stop() }
        let client = try fixture.client()
        client.send(fixture.request("GET", "/health"))
        let answer = await client.read(until: "\"ok\":true")
        #expect(answer.hasPrefix("HTTP/1.1 200"))
        #expect(answer.contains("Connection: close") && answer.contains("Content-Length:"))
        #expect(await client.sawEnd())
    }
}
