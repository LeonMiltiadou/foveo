import SwiftUI
import Testing
@testable import FoveoKit

@MainActor
struct SendPopoverTests {
    @Test func popoverTracksContentHeight() async throws {
        Outside.makeInert()
        let folder = try TempFolder()
        let shots = [Shot(url: folder.url.appendingPathComponent("capture.png"))]
        let unpaired = SendPopover.Session(shots: shots) { throw BridgeError.notPaired(local: false) }
        #expect(!unpaired.canSend)
        let session = SendPopover.Session(shots: shots) {
            try BridgeClient(url: BridgeClient.endpoint("http://127.0.0.1:1"), manualToken: UUID().uuidString)
        }

        let presentation = SendPresentation()
        func measure(_ name: String, model: SendPopover.Session) async throws -> CGFloat {
            let popover = presentation.popover
            let view = try #require(popover.contentViewController?.view)
            // Measure each state independently. On macOS 15 an off-screen host may still
            // report the previous layout until SwiftUI processes the published change.
            let content = SendPopover(session: model).background(Color(nsColor: .windowBackgroundColor))
            let host = NSHostingView(rootView: content)
            let size = host.fittingSize
            let deadline = ContinuousClock.now + .seconds(2)
            repeat {
                view.layoutSubtreeIfNeeded()
                if view.fittingSize == size && popover.contentSize == size { break }
                try await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
            #expect(size.width == 348)
            #expect(view.fittingSize == size, "Hosted view: \(name)")
            #expect(popover.contentSize == size, "Popover: \(name)")
            if let path = ProcessInfo.processInfo.environment["FOVEO_RENDERS"] {
                host.setFrameSize(popover.contentSize)
                host.layoutSubtreeIfNeeded()
                let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let data = try #require(rep.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
            }
            return size.height
        }

        presentation.prepare(unpaired) {}
        let setup = try await measure("unpaired", model: unpaired)
        presentation.prepare(session) {}
        #expect(!session.canSend)
        let checking = try await measure("checking", model: session)
        #expect(setup >= checking)
        session.state = .connected([])
        #expect(session.canSend)
        let initial = try await measure("connected", model: session)
        let review = BridgeTarget(id: "review", name: "Review")
        session.state = .connected([review])
        let picker = try await measure("targets", model: session)
        #expect(picker > initial)
        session.target = review
        _ = try await measure("direct", model: session)
        session.sendFailed(BridgeError.batchLimit)
        #expect(session.canSend)
        _ = try await measure("combined", model: session)
        session.errorMessage = nil
        session.sendFailed(BridgeError.unreachable)
        #expect(!session.canSend)
        let failure = try await measure("error", model: session)
        #expect(failure < picker)
        session.state = .connected([])
        session.sendFailed(BridgeError.unauthorized)
        #expect(!session.canSend)
        _ = try await measure("unauthorized", model: session)
        session.state = .sent("Saved to your AI inbox. Paste the copied prompt into chat.")
        #expect(!session.canSend)
        let success = try await measure("success", model: session)
        #expect(success < initial)

        let remote = SendPopover.Session(shots: shots) {
            try BridgeClient(url: BridgeClient.endpoint("https://ai.example.com/inbox"), manualToken: UUID().uuidString)
        }
        #expect(remote.client?.inboxLocation == "ai.example.com")
        remote.state = .connected([])
        presentation.prepare(remote) {}
        let withoutPins = try await measure("remote-send", model: remote)

        let edits = Markup(items: [Annotation(tool: .counter, points: [.zero], color: .coral,
                                              width: 4, text: "Check alignment", number: 1)])
        #expect(edits.save(for: shots[0].url))
        let pinned = SendPopover.Session(shots: shots) { try #require(remote.client) }
        pinned.state = .connected([])
        presentation.prepare(pinned) {}
        #expect(pinned.pinCount == 1)
        let withPins = try await measure("remote-pins", model: pinned)
        #expect(withPins == withoutPins)
        pinned.state = .connected([review])
        let withPicker = try await measure("remote-pins-targets", model: pinned)
        #expect(withPicker > withPins)
    }
}
