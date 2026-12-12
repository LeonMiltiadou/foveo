import SwiftUI
import Testing
@testable import FoveoKit

@MainActor
struct SendPopoverTests {
    @Test func popoverTracksContentHeight() throws {
        let folder = try TempFolder()
        let shots = [Shot(url: folder.url.appendingPathComponent("capture.png"))]
        let unpaired = SendPopover.Session(shots: shots) { throw BridgeError.notPaired(local: false) }
        #expect(!unpaired.canSend)
        let session = SendPopover.Session(shots: shots) {
            try BridgeClient(url: BridgeClient.endpoint("http://127.0.0.1:1"), manualToken: UUID().uuidString)
        }

        let presentation = SendPresentation()
        func measure(_ name: String, model: SendPopover.Session) throws -> CGFloat {
            let popover = presentation.popover
            let view = try #require(popover.contentViewController?.view)
            view.layoutSubtreeIfNeeded()
            let size = view.fittingSize
            #expect(size.width == 348)
            #expect(popover.contentSize == size)
            if let path = ProcessInfo.processInfo.environment["FOVEO_RENDERS"] {
                let content = SendPopover(session: model).background(Color(nsColor: .windowBackgroundColor))
                let host = NSHostingView(rootView: content)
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
        let setup = try measure("unpaired", model: unpaired)
        presentation.prepare(session) {}
        #expect(!session.canSend)
        let checking = try measure("checking", model: session)
        #expect(setup > checking)
        session.state = .connected([])
        #expect(session.canSend)
        let initial = try measure("connected", model: session)
        let review = BridgeTarget(id: "review", name: "Review")
        session.state = .connected([review])
        let picker = try measure("targets", model: session)
        #expect(picker > initial)
        session.target = review
        _ = try measure("direct", model: session)
        session.sendFailed(BridgeError.batchLimit)
        #expect(session.canSend)
        _ = try measure("combined", model: session)
        session.errorMessage = nil
        session.sendFailed(BridgeError.unreachable)
        #expect(!session.canSend)
        let failure = try measure("error", model: session)
        #expect(failure < picker)
        session.state = .connected([])
        session.sendFailed(BridgeError.unauthorized)
        #expect(!session.canSend)
        _ = try measure("unauthorized", model: session)
        session.state = .sent("Saved to your AI inbox. Paste the copied prompt into chat.")
        #expect(!session.canSend)
        let success = try measure("success", model: session)
        #expect(success < initial)

        let remote = SendPopover.Session(shots: shots) {
            try BridgeClient(url: BridgeClient.endpoint("https://ai.example.com/inbox"), manualToken: UUID().uuidString)
        }
        #expect(remote.client?.inboxLocation == "ai.example.com")
        remote.state = .connected([])
        presentation.prepare(remote) {}
        _ = try measure("remote-send", model: remote)
    }
}
