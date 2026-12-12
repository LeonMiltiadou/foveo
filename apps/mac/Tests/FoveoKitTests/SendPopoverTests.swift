import SwiftUI
import Testing
@testable import FoveoKit

@MainActor
struct SendPopoverTests {
    @Test func popoverTracksContentHeight() throws {
        let folder = try TempFolder()
        let shots = [Shot(url: folder.url.appendingPathComponent("capture.png"))]
        let unpaired = SendPopover.Session(shots: shots) { throw BridgeError.notPaired(local: false) }
        #expect(unpaired.setupMessage == "Connect an AI agent to send screenshots straight into your chat.")
        let session = SendPopover.Session(shots: shots) {
            try BridgeClient(url: BridgeClient.endpoint("http://127.0.0.1:1"), manualToken: UUID().uuidString)
        }

        let presentation = SendPresentation()
        func measure(_ name: String) throws -> CGFloat {
            let popover = presentation.popover
            let view = try #require(popover.contentViewController?.view)
            view.layoutSubtreeIfNeeded()
            let size = view.fittingSize
            #expect(size.width == 348)
            #expect(popover.contentSize == size)
            if let path = ProcessInfo.processInfo.environment["FOVEO_RENDERS"] {
                let model = name == "unpaired" ? unpaired : session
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
        let setup = try measure("unpaired")
        presentation.prepare(session) {}
        let initial = try measure("connected")
        #expect(setup > initial)
        session.targets = [.init(id: "review", name: "Review")]
        let picker = try measure("targets")
        #expect(picker > initial)
        session.errorMessage = BridgeError.unreachable.localizedDescription
        let combined = try measure("combined")
        #expect(combined > picker)
        session.targets = []
        let failure = try measure("error")
        #expect(failure > initial)
        #expect(combined - failure == picker - initial)
        session.success = "Sent #1 · Prompt copied"
        let success = try measure("success")
        #expect(success < initial)
    }
}
