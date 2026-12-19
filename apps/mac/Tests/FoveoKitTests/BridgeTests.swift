import AppKit
import Testing
@testable import FoveoKit

@MainActor
struct BridgeTests {
    func picture(_ folder: TempFolder, _ name: String, note: String) throws -> URL {
        let url = folder.url.appendingPathComponent(name + ".png")
        let image = try #require(CGContext(data: nil, width: 300, height: 160, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        image.setFillColor(CGColor(gray: 1, alpha: 1))
        image.fill(CGRect(x: 0, y: 0, width: 300, height: 160))
        try ImageFile.writePNG(#require(image.makeImage()), to: url, pixelScale: 1)
        Usage.noteSource(CaptureSource(app: "Preview", window: "Layout"), for: url)
        let edits = Markup(items: [
            Annotation(tool: .redact, points: [.zero, CGPoint(x: 40, y: 20)], color: .redactFill, width: 4),
            Annotation(tool: .counter, points: [CGPoint(x: 90, y: 80)], color: .coral, width: 4, text: note, number: 1),
        ])
        #expect(edits.save(for: url))
        return url
    }

    @Test func pairingIsLocalAndManualTokensTakePrecedence() throws {
        let folder = try TempFolder()
        let config = try folder.file("config.json")
        let local = try BridgeClient.endpoint(BridgeSettings.defaultURL)
        let remote = try BridgeClient.endpoint("https://example.org/foveo")
        #expect(throws: BridgeError.notPaired(local: true)) { try BridgeClient(url: local, manualToken: "", config: config) }
        try JSONEncoder().encode(["token": UUID().uuidString]).write(to: config)
        #expect(throws: BridgeError.notPaired(local: false)) { try BridgeClient(url: remote, manualToken: "", config: config) }
        for invalid in ["http://example.org", "http://localhost.example.org", "http://localhost@example.org",
                        "https://example.org?query=1", "file:///tmp", "http://127.0.0.1:99999"] {
            #expect(throws: BridgeError.address) { try BridgeClient.endpoint(invalid) }
        }
        let value = UUID().uuidString
        let request = try BridgeClient(url: local, manualToken: value, config: config).request("captures", body: Data())
        let matches = request.value(forHTTPHeaderField: "X-Foveo-Token") == value &&
            request.value(forHTTPHeaderField: "Authorization") == "Bearer " + value
        #expect(matches)
        #expect(request.value(forHTTPHeaderField: "Origin") == nil)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    }

    @Test func editsAreRequiredAndRedactionIsOpaque() throws {
        let folder = try TempFolder()
        let url = try picture(folder, "first", note: "Align")
        let shot = Shot(url: url)
        let rendered = try #require(shot.renderedWithMarkup())
        let rep = NSBitmapImageRep(cgImage: rendered)
        let pixel = try #require(rep.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB))
        #expect(pixel.redComponent == 0 && pixel.alphaComponent == 1)
        let batch = try DesktopBatch([.init(shot)], note: "")
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(batch.captures[0].screenshotDataUrl == "data:image/png;base64," + png.base64EncodedString())
        try Data([0]).write(to: Markup.sidecarURL(for: url))
        #expect(throws: BridgeError.image) { try DesktopBatch([.init(shot)], note: "") }
    }

    @Test func savingIntoImageKeepsPaddedPinPositionsAndSource() throws {
        let folder = try TempFolder()
        let url = try picture(folder, "saved", note: "Align")
        let shot = Shot(url: url)
        var markup = try #require(shot.markup)
        markup.beautify.enabled = true
        #expect(shot.setMarkup(markup))
        Actions.flatten(shot)
        let batch = try DesktopBatch([.init(Shot(url: url))], note: "")
        #expect(batch.appName == "Preview")
        #expect(batch.pins == [.init(number: 1, note: "Align", captureIndex: 0, x: 114, y: 104)])
        #expect(shot.markup?.hasEditableMarks == false)
    }

    @Test func batchRenumberingKeepsEachFlattenedPinFace() throws {
        let folder = try TempFolder()
        let url = folder.url.appendingPathComponent("mixed.png")
        // Older sidecars recorded the drawing colour, but the rendered pin face was always slate.
        let old = Annotation(tool: .counter, points: [CGPoint(x: 90, y: 80)], color: .white,
                             width: 4, text: "First", number: 1)
        let new = Annotation(tool: .counter, points: [CGPoint(x: 190, y: 80)], color: .white,
                             width: 4, text: "Second", number: 2)
        // Reproduce the original badge in the PNG before adding an editable pin beside it.
        let slate = RGBA(15 / 255, 23 / 255, 42 / 255)
        let ring = RGBA(56 / 255, 189 / 255, 248 / 255)
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 300, pixelsHigh: 160,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        do {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
            NSColor.white.setFill()
            CGRect(x: 0, y: 0, width: 300, height: 160).fill()
            for (fraction, colour) in [(0.06, ring), (0.19, slate)] {
                let inset = old.counterRadius * fraction
                colour.ns.setFill()
                NSBezierPath(ovalIn: old.bounds.insetBy(dx: inset, dy: inset)).fill()
            }
            let font = NSFont.monospacedDigitSystemFont(ofSize: old.counterRadius * 1.08, weight: .bold)
            let label = NSAttributedString(string: "1", attributes: [.font: font, .foregroundColor: NSColor.white])
            label.draw(at: CGPoint(x: old.start.x - label.size().width / 2, y: old.start.y - label.size().height / 2))
        }
        try ImageFile.writePNG(#require(bitmap.cgImage), to: url, pixelScale: 1)
        #expect(Markup(items: [new], flattenedPins: [old]).save(for: url))
        Actions.flatten(Shot(url: url))
        // Render both paths through the same colour space, first alone, then after another capture.
        let input = DesktopBatch.Input(Shot(url: url))
        var single: [DesktopBatch.Pin] = []
        let saved = NSBitmapImageRep(cgImage: try DesktopBatch.render(input, index: 0, pins: &single))
        #expect(single.map(\.number) == [1, 2])

        var pins = [DesktopBatch.Pin(number: 1, note: "Previous shot", captureIndex: 0, x: 0, y: 0)]
        let result = try DesktopBatch.render(input, index: 1, pins: &pins)
        #expect(pins.map(\.number) == [1, 2, 3])
        let image = NSBitmapImageRep(cgImage: result)
        // Sample the background, original ring and both faces clear of the digits.
        for (x, colour) in [(68, RGBA.white), (73, ring), (77, slate), (177, RGBA.coral)] {
            let before = try #require(saved.colorAt(x: x, y: 80)?.usingColorSpace(.sRGB))
            let after = try #require(image.colorAt(x: x, y: 80)?.usingColorSpace(.sRGB))
            #expect(abs(before.redComponent - colour.r) < 0.02)
            #expect(abs(before.greenComponent - colour.g) < 0.02)
            #expect(abs(before.blueComponent - colour.b) < 0.02)
            #expect(after == before)
        }
        #expect((82...98).contains { x in saved.colorAt(x: x, y: 80) != image.colorAt(x: x, y: 80) })
    }

    @Test func batchRenumberingRespectsLaterFlattenedMarks() throws {
        let folder = try TempFolder()
        let shot = Shot(url: try picture(folder, "layered", note: "Align"))
        Actions.flatten(shot)

        func cover(_ y: CGFloat) throws {
            var markup = try #require(shot.markup)
            markup.items.append(Annotation(tool: .redact, points: [CGPoint(x: 60, y: y), CGPoint(x: 120, y: y + 30)],
                                           color: .redactFill, width: 4))
            #expect(shot.setMarkup(markup))
            Actions.flatten(shot)
        }
        func sent() throws -> NSBitmapImageRep {
            var pins = [DesktopBatch.Pin(number: 1, note: "First", captureIndex: 0, x: 0, y: 0)]
            let result = try DesktopBatch.render(.init(shot), index: 1, pins: &pins)
            #expect(pins.last?.number == 2)
            return NSBitmapImageRep(cgImage: result)
        }
        try cover(50)
        let partial = try sent()
        let stored = NSBitmapImageRep(cgImage: try #require(shot.renderedWithMarkup()))
        func changed(in rows: Range<Int>) -> Bool {
            rows.contains { y in
                (70..<110).contains { x in partial.colorAt(x: x, y: y) != stored.colorAt(x: x, y: y) }
            }
        }
        #expect(!changed(in: 60..<80))
        #expect(changed(in: 80..<100))
        try cover(80)
        let covered = try sent()
        let saved = try #require(shot.renderedWithMarkup())
        let unchanged = covered.representation(using: .png, properties: [:]) ==
            NSBitmapImageRep(cgImage: saved).representation(using: .png, properties: [:])
        #expect(unchanged)
    }

    @Test func placeEditMoveAndRemovePin() throws {
        let folder = try TempFolder()
        let url = try picture(folder, "first", note: "Align")
        let model = try #require(EditorModel(shot: Shot(url: url)))
        let canvas = CanvasView(model: model)
        canvas.frame = CGRect(x: 0, y: 0, width: 400, height: 260)
        model.tool = .counter
        func event(_ type: NSEvent.EventType, x: CGFloat, command: Bool = false) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: canvas.geometry.toView(CGPoint(x: x, y: 80)),
                              modifierFlags: command ? .command : [], timestamp: 0, windowNumber: 0,
                              context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        canvas.mouseDown(with: event(.leftMouseDown, x: 190))
        canvas.textEdit?.field.stringValue = "Widen"
        canvas.commitText()
        #expect(model.markup.items.last?.number == 2)
        canvas.mouseDown(with: event(.leftMouseDown, x: 190, command: true))
        canvas.mouseDragged(with: event(.leftMouseDragged, x: 210, command: true))
        canvas.mouseUp(with: event(.leftMouseUp, x: 210))
        #expect(model.markup.items.last?.start.x == 210)
        canvas.mouseDown(with: event(.leftMouseDown, x: 210))
        #expect(canvas.textEdit?.field.stringValue == "Widen")
        canvas.textEdit?.field.stringValue = "Reduce"
        canvas.commitText()
        canvas.mouseDown(with: event(.leftMouseDown, x: 90))
        canvas.textEdit?.field.stringValue = ""
        canvas.commitText()
        #expect(model.markup.items.last?.number == 1)
        #expect(model.markup.items.last?.text == "Reduce")
        model.undo()
        #expect(model.markup.items.last?.number == 2)
    }

    @Test(.timeLimit(.minutes(1))) func realBridgeRoundTrip() async throws {
        let folder = try TempFolder()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", DevApp.root.appendingPathComponent("scripts/test-bridge.mjs").path]
        process.environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin",
                               "FOVEO_DIR": folder.url.path]
        let output = Pipe(), input = Pipe()
        process.standardOutput = output
        process.standardInput = input
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let port = try #require(Int(String(decoding: await LineReader.chunk(output.fileHandleForReading), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)), "Run npm ci and npm run build:mcp at the repository root")
        let client = try BridgeClient(url: BridgeClient.endpoint("http://127.0.0.1:\(port)"), manualToken: "",
                                      config: folder.url.appendingPathComponent("config.json"))
        try await client.verifyLocalBridge()
        let link = try await client.browserLink()
        #expect(link.url.fragment?.count == 32)
        let receipt = try #require(link.receipt)
        #expect(try await client.browserStatus(receipt) == .pending)
        let wrongToken = try BridgeClient(url: BridgeClient.endpoint("http://127.0.0.1:\(port)"), manualToken: UUID().uuidString)
        await #expect(throws: BridgeError.unauthorized) { try await wrongToken.targets() }
        #expect(try await client.connectedTargets().count == 1)
        #expect(try await client.batches().isEmpty)
        let target = try #require(try await client.targets().first)
        #expect(target.name == "Review")
        let store = ShotStore()
        let first = try picture(folder, "first", note: "Align")
        let second = try picture(folder, "second", note: "Widen")
        store.add(second, created: .distantFuture)
        store.add(try folder.file("animation.gif"))
        store.add(first, created: .distantPast)
        let shots = store.stillsOldestFirst
        #expect(shots.map(\.url) == [first, second])
        for count in 1...2 {
            let batch = try DesktopBatch(shots.prefix(count).map(DesktopBatch.Input.init), note: "Review \(count)",
                                         target: count == 2 ? target : nil)
            let expected = [DesktopBatch.Pin(number: 1, note: "Align", captureIndex: 0, x: 90, y: 80),
                            DesktopBatch.Pin(number: 2, note: "Widen", captureIndex: 1, x: 90, y: 80)]
            #expect(batch.pins == Array(expected.prefix(count)))
            let receipt = try await client.send(batch)
            #expect(receipt.batchId == "#\(count)")
            #expect(receipt.prompt.contains(receipt.batchId))
            if count == 2 {
                #expect(receipt.dispatched == true)
                #expect(receipt.targetName == target.name)
            } else {
                #expect(receipt.dispatched == nil)
            }
            try input.fileHandleForWriting.write(contentsOf: batch.encoded() + Data([10]))
        }
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        await #expect(throws: BridgeError.unreachable) { try await client.targets() }
        #expect(try Markup.read(for: second)?.items.last?.number == 1)
    }
}
