import Foundation
import Network

/// Every cap the hub enforces on connections, in one place so tests can shrink them.
struct HubLimits: Sendable {
    /// Ordinary requests in flight at once. Parked and streaming connections are not counted here.
    var shortConnections = 32
    /// Parked long polls and event streams together. The next one is answered 503.
    var longLived = 8
    /// How long a request may take to arrive and its answer to leave.
    var requestDeadline: TimeInterval = 30
    /// The longest a route may park a connection, whatever it asks for.
    var maxPark: TimeInterval = 60
    /// Bytes an event stream may have queued for a reader that is not reading before it is dropped.
    var streamPendingBytes = 512 * 1024
    /// How long queued stream bytes may sit with no progress before the reader is dropped.
    var streamStall: TimeInterval = 10
    /// An idle stream gets a comment this often, so a vanished reader is noticed.
    var streamKeepalive: TimeInterval = 15
    var streamTick: TimeInterval = 1

    static let standard = HubLimits()
}

/// Why a parked request or a stream ended.
enum HubEnd: Equatable, Sendable {
    case completed, timedOut, disconnected, slowReader, shutdown
}

/// What a route decided. Everything before Hands answers with `.response`.
enum HubOutcome {
    case response(HubResponse)
    /// Hold the connection without blocking the hub. `attach` runs on the hub queue and receives the
    /// handle to complete later from any thread. If nothing completes it, `timeoutResponse` is sent.
    case parked(timeout: TimeInterval, timeoutResponse: HubResponse, attach: (HubParkedRequest) -> Void)
    /// Turn the connection into a text/event-stream. `attach` runs on the hub queue.
    case stream(attach: (HubEventStream) -> Void)

    /// The immediate answer, when there is one.
    var response: HubResponse? {
        if case .response(let response) = self { response } else { nil }
    }
}

/// Where routes outside the Eyes inbox are served (Hands). It runs on the hub queue after origin,
/// token and scope are settled, and must not block: park, or hand the work to another queue.
protocol HubRouteProvider: AnyObject, Sendable {
    func respond(to request: HubRequest, principal: HubPrincipal) throws -> HubOutcome
    /// Extra MCP tools for tools/list on `/mcp`, given who is asking.
    func mcpTools(for principal: HubPrincipal) -> [JSONObject]
    /// Answers an MCP message itself (a Hands tool call), or nil to leave it to the Eyes inbox. `agent`: the
    /// calling client's `clientInfo.name`, when its session is known.
    func mcp(_ message: JSONObject, principal: HubPrincipal, agent: String?) -> HubOutcome?
    /// Calls `changed` (from any queue) whenever the extra tools come or go.
    func observeTools(_ changed: @escaping @Sendable () -> Void)
    /// A client was just handed a tool list with (or without) the extra tools.
    func servedTools(handsVisible: Bool)
}

extension HubRouteProvider {
    func mcpTools(for principal: HubPrincipal) -> [JSONObject] { [] }
    func mcp(_ message: JSONObject, principal: HubPrincipal, agent: String?) -> HubOutcome? { nil }
    func observeTools(_ changed: @escaping @Sendable () -> Void) {}
    func servedTools(handsVisible: Bool) {}
}

/// A connection held open for a deferred answer.
final class HubParkedRequest: @unchecked Sendable {
    private let link: HubLink
    fileprivate init(_ link: HubLink) { self.link = link }

    /// Called on the hub queue when the park ends for any reason. Drop your reference to it here.
    var onEnd: ((HubEnd) -> Void)? {
        get { link.onEnd }
        set { link.onEnd = newValue }
    }

    /// Answers the parked request. Safe from any thread. Only the first call, or the timeout, wins.
    func complete(_ response: HubResponse) {
        link.queue.async { [link] in link.finishParked(response, .completed) }
    }
}

/// A connection streaming server-sent events. Every send is bounded: a reader that stops reading is
/// dropped, and the hub is never made to wait for it.
final class HubEventStream: @unchecked Sendable {
    private let link: HubLink
    private let lock = NSLock()
    private var open = true
    private var pendingBytes = 0
    private var pendingCount = 0
    private var lastProgress = Date()
    private var lastWrite = Date()

    fileprivate init(_ link: HubLink) { self.link = link }

    var onEnd: ((HubEnd) -> Void)? {
        get { link.onEnd }
        set { link.onEnd = newValue }
    }

    var isOpen: Bool { lock.withLock { open } }

    /// One event. Safe from any thread. False means the stream is closed or the reader was dropped,
    /// and nothing was queued.
    @discardableResult
    func send(event: String? = nil, data: String, id: String? = nil) -> Bool {
        func line(_ value: String) -> String { value.filter { $0 != "\n" && $0 != "\r" } }
        var frame = ""
        if let id { frame += "id: \(line(id))\n" }
        if let event { frame += "event: \(line(event))\n" }
        for part in data.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            frame += "data: \(part.filter { $0 != "\r" })\n"
        }
        return send(raw: frame + "\n")
    }

    /// A comment line (": text"), which readers ignore. Used to say the stream is connected.
    @discardableResult
    func comment(_ text: String) -> Bool {
        send(raw: ": \(text.filter { $0 != "\n" && $0 != "\r" })\n\n")
    }

    @discardableResult
    private func send(raw frame: String) -> Bool {
        let bytes = Data(frame.utf8)
        let verdict: Bool? = lock.withLock {
            guard open else { return nil }
            if pendingBytes + bytes.count > link.limits.streamPendingBytes {
                open = false
                return false
            }
            if pendingCount == 0 { lastProgress = Date() }
            pendingBytes += bytes.count
            pendingCount += 1
            lastWrite = Date()
            return true
        }
        guard let verdict else { return false }
        if !verdict {
            link.queue.async { [link] in link.close(.slowReader) }
            return false
        }
        link.queue.async { [link, weak self] in
            guard link.phase == .streaming else { return }
            link.connection.send(content: bytes, contentContext: .defaultMessage, isComplete: false,
                                 completion: .contentProcessed { error in self?.processed(bytes.count, failed: error != nil) })
        }
        return true
    }

    private func processed(_ count: Int, failed: Bool) {
        lock.withLock {
            pendingBytes -= count
            pendingCount -= 1
            lastProgress = Date()
        }
        if failed { link.queue.async { [link] in link.close(.disconnected) } }
    }

    fileprivate func markClosed() { lock.withLock { open = false } }

    /// Ends the stream once what is queued has been written.
    func close() {
        lock.withLock { open = false }
        link.queue.async { [link] in link.finishStream() }
    }

    /// Hub queue, once per tick: drop a reader that has stopped, and keep an idle stream alive.
    fileprivate func tick() -> Bool {
        enum Step { case stalled, keepalive, nothing }
        let now = Date()
        let step: Step = lock.withLock {
            guard open else { return .nothing }
            if pendingCount > 0, now.timeIntervalSince(lastProgress) > link.limits.streamStall {
                open = false
                return .stalled
            }
            return pendingCount == 0 && now.timeIntervalSince(lastWrite) >= link.limits.streamKeepalive ? .keepalive : .nothing
        }
        switch step {
        case .stalled: return false
        case .keepalive: send(raw: ": keepalive\n\n")
        case .nothing: break
        }
        return true
    }
}

/// One accepted connection. Everything here runs on the hub queue.
final class HubLink: @unchecked Sendable {
    enum Phase { case reading, responding, parked, streaming, closed }

    let connection: NWConnection
    let queue: DispatchQueue
    let limits: HubLimits
    private(set) var phase = Phase.reading
    var allowedOrigin: String?
    var onClosed: (() -> Void)?
    var onEnd: ((HubEnd) -> Void)?
    private var deadline: DispatchWorkItem?
    private var events: HubEventStream?

    init(_ connection: NWConnection, queue: DispatchQueue, limits: HubLimits) {
        self.connection = connection
        self.queue = queue
        self.limits = limits
    }

    private func setDeadline(_ seconds: TimeInterval, _ action: @escaping () -> Void) {
        deadline?.cancel()
        let item = DispatchWorkItem(block: action)
        deadline = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    /// Slow or stalled requests and unread answers are cut off after the request deadline.
    func armDeadline() {
        setDeadline(limits.requestDeadline) { [weak self] in self?.close(.timedOut) }
    }

    func close(_ reason: HubEnd) {
        guard phase != .closed else { return }
        phase = .closed
        deadline?.cancel()
        deadline = nil
        events?.markClosed()
        events = nil
        connection.cancel()
        onClosed?()
        onClosed = nil
        end(reason)
    }

    private func end(_ reason: HubEnd) {
        let callback = onEnd
        onEnd = nil
        callback?(reason)
    }

    func respond(_ response: HubResponse) {
        guard phase == .reading || phase == .parked else { return }
        phase = .responding
        armDeadline()
        connection.send(content: response.bytes(origin: allowedOrigin), completion: .contentProcessed { [weak self] _ in
            self?.close(.completed)
        })
    }

    func park(timeout: TimeInterval, timeoutResponse: HubResponse, attach: (HubParkedRequest) -> Void) {
        guard phase == .reading else { return }
        phase = .parked
        setDeadline(min(max(timeout, 0), limits.maxPark)) { [weak self] in self?.finishParked(timeoutResponse, .timedOut) }
        watch()
        attach(HubParkedRequest(self))
    }

    func finishParked(_ response: HubResponse, _ reason: HubEnd) {
        guard phase == .parked else { return }
        end(reason)
        respond(response)
    }

    func stream(attach: (HubEventStream) -> Void) {
        guard phase == .reading else { return }
        phase = .streaming
        deadline?.cancel()
        deadline = nil
        let head = HubResponse(status: 200, contentType: "text/event-stream; charset=utf-8").head(origin: allowedOrigin, length: nil)
        connection.send(content: Data(head.utf8), contentContext: .defaultMessage, isComplete: false,
                        completion: .contentProcessed { [weak self] error in if error != nil { self?.close(.disconnected) } })
        let stream = HubEventStream(self)
        events = stream
        watch()
        tick()
        attach(stream)
    }

    func finishStream() {
        guard phase == .streaming else { return }
        phase = .responding
        end(.completed)
        armDeadline()
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] _ in self?.close(.completed) })
    }

    private func tick() {
        queue.asyncAfter(deadline: .now() + limits.streamTick) { [weak self] in
            guard let self, self.phase == .streaming, let events = self.events else { return }
            if events.tick() { self.tick() } else { self.close(.slowReader) }
        }
    }

    /// A parked or streaming client sends nothing more. Any close or error ends it, so a vanished
    /// client is noticed at once and anything it does send is discarded.
    private func watch() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, done, error in
            guard let self, self.phase == .parked || self.phase == .streaming else { return }
            if error != nil || done { self.close(.disconnected) } else { self.watch() }
        }
    }
}
