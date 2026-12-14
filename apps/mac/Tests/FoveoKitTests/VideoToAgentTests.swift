import AppKit
import AVFoundation
import Testing
@testable import FoveoKit

/// Writes real H.264 `.mov` files frame by frame, so the video tests read what a screen recording is.
enum SyntheticMovie {
    /// `draw` paints each frame at time `t` (seconds) into a top-left-origin context of `size`.
    static func make(_ url: URL, size: CGSize, fps: Int32 = 10, duration: Double,
                     draw: (CGContext, Double) -> Void) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
        ])
        try #require(writer.canAdd(input))
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let count = Int((duration * Double(fps)).rounded())
        for i in 0..<count {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary,
                                &buffer)
            let pixels = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let context = try #require(CGContext(
                data: CVPixelBufferGetBaseAddress(pixels), width: Int(size.width), height: Int(size.height),
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixels),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
            draw(context, Double(i) / Double(fps))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            try #require(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: fps)))
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        try #require(writer.status == .completed)
    }

    /// A light settings page that changes at 1.5 s (popover), 3.0 s (dark modal) and 4.5 s (toast).
    static func scenes(_ url: URL, size: CGSize = CGSize(width: 1920, height: 1080), duration: Double = 6) throws {
        try make(url, size: size, duration: duration) { context, t in
            let w = size.width, h = size.height
            context.setFillColor(CGColor(red: 0.98, green: 0.976, blue: 0.97, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: w, height: h))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: w, height: h * 0.12))
            context.setFillColor(CGColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1))
            context.fill(CGRect(x: w * 0.05, y: h * 0.04, width: w * 0.12, height: h * 0.04))
            // A "live key" row that has to be redacted.
            context.setFillColor(CGColor(red: 0.95, green: 0.94, blue: 0.92, alpha: 1))
            context.fill(CGRect(x: w * 0.08, y: h * 0.7, width: w * 0.5, height: h * 0.1))
            context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.3, alpha: 1))
            for i in 0..<12 { context.fill(CGRect(x: w * (0.1 + 0.035 * Double(i)), y: h * 0.73, width: w * 0.022, height: h * 0.04)) }
            if t >= 1.5 && t < 3.0 {  // A popover opens.
                context.setFillColor(CGColor(red: 0.88, green: 0.32, blue: 0.24, alpha: 1))
                context.fill(CGRect(x: w * 0.35, y: h * 0.15, width: w * 0.3, height: h * 0.4))
            }
            if t >= 3.0 && t < 4.5 {  // A dark modal covers most of the page.
                context.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.14, alpha: 1))
                context.fill(CGRect(x: w * 0.1, y: h * 0.1, width: w * 0.8, height: h * 0.55))
            }
            if t >= 4.5 {  // A toast slides in.
                context.setFillColor(CGColor(red: 0.18, green: 0.66, blue: 0.35, alpha: 1))
                context.fill(CGRect(x: w * 0.62, y: h * 0.82, width: w * 0.34, height: h * 0.12))
            }
        }
    }
}

/// Reads one pixel (RGBA, 0...255) from a PNG, top-left origin.
func pixel(_ png: Data, _ x: Int, _ y: Int) throws -> [UInt8] {
    let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    var rgba = [UInt8](repeating: 0, count: 4)
    try rgba.withUnsafeMutableBytes { bytes in
        let context = try #require(CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
    }
    return rgba
}

func pngSize(_ png: Data) throws -> CGSize {
    let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    return CGSize(width: image.width, height: image.height)
}

@MainActor
struct VideoToAgentTests {
    // MARK: Smart keyframes

    @Test func smartKeyframesFindTheRealSceneChanges() throws {
        let folder = try TempFolder()
        let url = folder.url.appendingPathComponent("Screen Recording.mov")
        try SyntheticMovie.scenes(url, size: CGSize(width: 640, height: 360))
        let clip = try VideoFrames.clipNow(url)
        #expect(abs(clip.duration - 6) < 0.15)
        #expect(clip.size == CGSize(width: 640, height: 360))
        #expect(clip.fileBytes > 0)
        let frames = try VideoFrames.keyframes(url, duration: clip.duration)
        #expect((VideoEdits.minFrames...VideoEdits.maxFrames).contains(frames.count))
        #expect(frames.first?.time == 0 && frames.first?.reason == .start)
        #expect(frames.last?.reason == .end && (frames.last?.time ?? 0) > 5.5)
        #expect(frames.map(\.time) == frames.map(\.time).sorted())
        for change in [1.5, 3.0, 4.5] {
            // The first sample after each change is kept, a beat after it happened at most.
            #expect(frames.contains { $0.reason == .change && $0.time >= change - 0.05 && $0.time <= change + 0.35 },
                    "no keyframe right after \(change)s in \(frames.map(\.time))")
        }
        for (a, b) in zip(frames, frames.dropFirst()) { #expect(b.time - a.time >= VideoEdits.sameMoment) }
    }

    @Test func calmClipsStillGetAFewEvenFrames() {
        let times = VideoFrames.sampleTimes(duration: 4)
        let frames = VideoFrames.pick(times: times, changes: times.map { _ in 0 }, duration: 4)
        #expect(frames.count == VideoEdits.minFrames)
        #expect(frames.first?.time == 0 && frames.last?.reason == .end)
        let busy = VideoFrames.pick(times: times, changes: times.indices.map { Double($0 % 3) * 0.1 }, duration: 4)
        #expect(busy.count <= VideoEdits.maxFrames)
    }

    // MARK: Frames, pins and redactions

    @Test func pinsLockTheirFrameAndFramesToggle() {
        var edits = VideoEdits(frames: [.init(time: 0, reason: .start), .init(time: 1.4, reason: .change),
                                        .init(time: 3.8, reason: .change), .init(time: 6.3, reason: .end)])
        let pinned = edits.frames[1]
        edits.addPin(at: 1.42, x: 0.5, y: 0.2, note: "Popover clips")
        #expect(edits.frames.count == 4)  // 1.4 already is that moment.
        #expect(edits.isLocked(pinned))
        edits.toggle(pinned.id)
        #expect(edits.frames[1].included)  // Pinned frames can't be left out.
        edits.toggle(edits.frames[0].id)
        #expect(!edits.frames[0].included)
        #expect(edits.sentFrames.map(\.time) == [1.4, 3.8, 6.3])
        // A pin at a new moment adds (and keeps) a frame there.
        edits.addPin(at: 2.1, x: 0.3, y: 0.3)
        #expect(edits.frames.map(\.time) == [0, 1.4, 2.1, 3.8, 6.3])
        #expect(edits.frames[2].reason == .pinned)
        #expect(edits.pins.map(\.time) == [1.4, 2.1])
        #expect(edits.number(of: edits.pins[1].id) == 2)
        // "+ Frame" on an excluded moment brings it back rather than adding a twin.
        let (frame, added) = edits.ensureFrame(at: 0.05, reason: .manual)
        #expect(!added && frame.time == 0 && edits.frames[0].included)
        let box = edits.addRedaction(from: CGPoint(x: 0.6, y: 0.8), to: CGPoint(x: 0.1, y: 0.7))
        #expect(box.map { abs($0.x - 0.1) < 1e-9 && abs($0.y - 0.7) < 1e-9 && abs($0.width - 0.5) < 1e-9 && abs($0.height - 0.1) < 1e-9 } == true)
        let tiny = edits.addRedaction(from: .zero, to: CGPoint(x: 0.001, y: 0.001))
        #expect(tiny == nil)
        #expect(edits.redactions.count == 1)
    }

    @Test func redactionsBurnIntoEveryFrameAndPinsKeepTheirMoment() throws {
        let folder = try TempFolder()
        let url = folder.url.appendingPathComponent("Screen Recording 2026-12-14.mov")
        try SyntheticMovie.scenes(url)
        let clip = try VideoFrames.clipNow(url)
        var edits = VideoEdits(frames: try VideoFrames.keyframes(url, duration: clip.duration))
        let added = edits.addRedaction(from: CGPoint(x: 0.08, y: 0.7), to: CGPoint(x: 0.58, y: 0.8))
        let key = try #require(added)
        edits.addPin(at: 2.1, x: 0.5, y: 0.35, note: "Popover sits behind the header")
        edits.addPin(at: 3.6, x: 0.25, y: 0.3, note: "Modal flickers here")
        edits.voice = [.init(time: 1.4, text: "When I click Upgrade,"), .init(time: 2.1, text: "the popover flashes")]
        let excluded = try #require(edits.frames.first { !edits.isLocked($0) && $0.reason == .change })
        edits.toggle(excluded.id)
        #expect(Markup(video: edits).save(for: url))

        let shot = Shot(url: url, loadPreview: false)
        let batch = try DesktopBatch([.init(shot)], note: "Fix the flicker")
        let sent = edits.sentFrames
        #expect(batch.captures.count == sent.count)
        #expect(!sent.contains { $0.id == excluded.id })
        #expect(batch.windowTitle == "Screen recording · 6.0s")
        for capture in batch.captures {
            let size = try pngSize(capture.png)
            #expect(size == CGSize(width: 1440, height: 810))  // 1920 × 1080 scaled to a 1440 long edge.
            // Every corner and the middle of the key row is solid black in every frame.
            let box = CGRect(x: key.x * size.width, y: key.y * size.height, width: key.width * size.width, height: key.height * size.height)
            for point in [CGPoint(x: box.minX + 3, y: box.minY + 3), CGPoint(x: box.maxX - 4, y: box.maxY - 4),
                          CGPoint(x: box.midX, y: box.midY), CGPoint(x: box.minX + 3, y: box.maxY - 4)] {
                let rgba = try pixel(capture.png, Int(point.x), Int(point.y))
                #expect(rgba[0] == 0 && rgba[1] == 0 && rgba[2] == 0 && rgba[3] == 255, "not black at \(point): \(rgba)")
            }
        }
        // Pins are numbered in time order, sit on their own frame, and carry their moment.
        #expect(batch.pins.map(\.number) == [1, 2])
        #expect(batch.pins.map(\.note) == ["[2.1s] Popover sits behind the header", "[3.6s] Modal flickers here"])
        let pinnedFrames = batch.pins.map { sent[$0.captureIndex].time }
        #expect(pinnedFrames == [2.1, 3.6])
        let first = try #require(batch.pins.first)
        #expect(first.x == 720 && first.y == (0.35 * 810).rounded())
        // The coral pin is drawn into its frame (left of its white number).
        let badge = try pixel(batch.captures[first.captureIndex].png, 720 - 11, Int((0.35 * 810).rounded()))
        #expect(badge[0] > 180 && badge[1] < 120 && badge[2] < 110, "no coral pin: \(badge)")
        // The note tells any agent what it's looking at.
        let index = sent.enumerated().map { "Frame \($0.offset + 1): \(VideoEdits.stamp($0.element.time))" }.joined(separator: " · ")
        #expect(batch.batchNote.contains("Screen recording · 6.0s · \(sent.count) keyframes"))
        #expect(batch.batchNote.contains(index))
        #expect(batch.batchNote.contains("1 redaction burned into every frame"))
        #expect(batch.batchNote.contains("Voice note (on-device): [1.4s] When I click Upgrade, [2.1s] the popover flashes"))
        #expect(batch.batchNote.hasSuffix("Note: Fix the flicker"))
        // Small and fast: well inside the Hub's request limit.
        let json = try batch.encoded()
        #expect(json.count < DesktopBatch.requestLimit / 2)
    }

    @Test func aRecordingSentStraightFromTheStackGetsSmartKeyframes() throws {
        let folder = try TempFolder()
        let url = folder.url.appendingPathComponent("Screen Recording.mov")
        try SyntheticMovie.scenes(url, size: CGSize(width: 800, height: 500))
        let still = try BridgeTests().picture(folder, "still", note: "Align")
        let batch = try DesktopBatch([.init(Shot(url: still, loadPreview: false)), .init(Shot(url: url, loadPreview: false))], note: "")
        #expect((1 + VideoEdits.minFrames...1 + VideoEdits.maxFrames).contains(batch.captures.count))
        // The still keeps capture 0 and pin 1; the recording's frames follow and are numbered from 2.
        #expect(batch.pins.map(\.captureIndex) == [0])
        #expect(batch.batchNote.hasPrefix("Screen recording · 6.0s"))
        #expect(batch.batchNote.contains("Frame 2: 0.0s"))
        #expect(try pngSize(batch.captures[1].png) == CGSize(width: 800, height: 500))  // Never scaled up.
        #expect(Markup.load(for: url) == nil)  // Sending never writes edits.
    }

    // MARK: Hub round trip

    @Test func multiFramePinsAndVoiceReachGetPins() async throws {
        let inbox = try await TestInbox()
        defer { inbox.hub.stop() }
        let url = inbox.folder.url.appendingPathComponent("Screen Recording.mov")
        try SyntheticMovie.scenes(url, size: CGSize(width: 960, height: 540))
        let clip = try VideoFrames.clipNow(url)
        var edits = VideoEdits(frames: try VideoFrames.keyframes(url, duration: clip.duration))
        edits.addPin(at: 1.6, x: 0.5, y: 0.3, note: "Popover opens behind the sticky header")
        edits.addPin(at: 4.6, x: 0.8, y: 0.85, note: "Toast covers the Save button")
        edits.addRedaction(from: CGPoint(x: 0.08, y: 0.7), to: CGPoint(x: 0.58, y: 0.8))
        edits.voice = [.init(time: 1.5, text: "Here the popover flashes")]
        #expect(Markup(video: edits).save(for: url))
        let batch = try DesktopBatch([.init(Shot(url: url, loadPreview: false))], note: "Upgrade modal flicker")
        let receipt = try await inbox.client.send(batch)
        #expect(receipt.batchId == "#1")

        let result = try await inbox.tool("get_pins", ["batchId": "#1"])
        let info = try #require(result["structuredContent"] as? JSONObject)
        let pins = try #require(info["pins"] as? [JSONObject])
        let sent = edits.sentFrames
        #expect(pins.map { $0.string("note") } == ["[1.6s] Popover opens behind the sticky header", "[4.6s] Toast covers the Save button"])
        // Each pin lands on its nearest keyframe (a frame within 0.15 s is the same moment).
        let nearest = edits.pins.compactMap { pin in edits.frameIndex(for: pin).map { edits.frames[$0].time } }
        #expect(pins.compactMap { $0["captureIndex"] as? Int }.map { sent[$0].time } == nearest)
        #expect(zip(nearest, [1.6, 4.6]).allSatisfy { abs($0 - $1) < VideoEdits.sameMoment })
        let stored = try #require((info["batches"] as? [JSONObject])?.first)
        #expect(stored.string("source") == "desktop")
        #expect(stored.string("batchNote").contains("Frame 1: 0.0s"))
        #expect(stored.string("batchNote").contains("[1.5s] Here the popover flashes"))
        #expect(stored.string("batchNote").contains("Upgrade modal flicker"))
        let blocks = try #require(result["content"] as? [JSONObject])
        let text = try #require(blocks.first?.string("text"))
        #expect(text.contains("Frame \((pins[1]["captureIndex"] as? Int ?? 0) + 1) · open: [4.6s] Toast covers the Save button"))
        #expect(text.contains("Voice note (on-device)"))
        let images = blocks.filter { $0.string("type") == "image" }
        #expect(images.count == sent.count)
        let identical = images.map { "data:image/png;base64," + $0.string("data") } == batch.captures.map(\.screenshotDataUrl)
        #expect(identical)
    }

    // MARK: Editor

    @Test func editorPinsFramesAndSavesToTheHiddenSidecar() async throws {
        Outside.makeInert()
        let folder = try TempFolder()
        let url = folder.url.appendingPathComponent("Screen Recording.mov")
        try SyntheticMovie.scenes(url, size: CGSize(width: 640, height: 360))
        let shot = Shot(url: url, loadPreview: false)
        let model = VideoEditorModel(shot: shot)
        model.attach()
        defer { model.detach() }
        await model.load()
        let found = model.edits.frames.count
        #expect((VideoEdits.minFrames...VideoEdits.maxFrames).contains(found))
        #expect(model.still != nil)
        #expect(model.thumbnails.count == found && model.frameBytes.count == found)
        #expect(model.estimatedBytes > 0 && model.estimatedBytes < Int(model.clip?.fileBytes ?? 0) * 20)
        #expect(model.sizeBadge.hasPrefix("\(found) frames · ~"))

        model.seek(2.04)
        model.dropPin(x: 0.4, y: 0.4)
        #expect(model.edits.pins.first?.time == 2.0)
        #expect(model.focusPin == model.edits.pins.first?.id)
        model.step(0.1)
        #expect(abs(model.time - 2.1) < 0.0001)
        model.addFrame()
        #expect(model.toast == "2.0s is already a frame, now included")
        let gap = try #require(stride(from: 0.5, to: 5.5, by: 0.1).map(VideoEdits.round).first { t in
            model.edits.frames.allSatisfy { abs($0.time - t) >= 0.25 }
        })
        model.seek(gap)
        model.addFrame()
        #expect(model.toast == "Frame captured at \(VideoEdits.stamp(gap))")
        #expect(model.edits.frames.contains { $0.time == gap && $0.reason == .manual })
        model.tool = .redact
        model.redact(from: CGPoint(x: 0.1, y: 0.7), to: CGPoint(x: 0.6, y: 0.8))
        #expect(model.edits.redactions.count == 1)
        let pinned = try #require(model.edits.frames.first { model.edits.isLocked($0) })
        model.toggleFrame(pinned.id)
        #expect(model.toast == "Has a pin, always sent")
        #expect(model.hasChanges)
        // The open editor's unsaved edits are what a send would use.
        #expect(DesktopBatch.Input(shot).edits?.video == model.edits)
        #expect(model.save())
        #expect(!model.hasChanges)

        let visible = try FileManager.default.contentsOfDirectory(atPath: folder.url.path).filter { !$0.hasPrefix(".") }
        #expect(visible == ["Screen Recording.mov"])  // Nothing new clutters the folder.
        let saved = try #require(try Markup.read(for: url)?.video)
        #expect(saved == model.edits)
        #expect(VideoEditorModel(shot: Shot(url: url, loadPreview: false)).edits == saved)
        #expect(Shot(url: url).markup?.pinCount == 1)

        let board = NSPasteboard(name: NSPasteboard.Name("foveo-video-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        #expect(await model.copy(board: board))
        let items = try #require(board.pasteboardItems)
        #expect(items.count == model.sentFrames.count)
        #expect(items.first?.string(forType: .string)?.contains("Frame 1: 0.0s") == true)
    }

    // MARK: Voice

    @Test func voicePhrasesTakeThePlayheadTimeAndNeverAskWhenInert() async {
        let words: [VoiceNote.Word] = [
            .init(text: "When", at: 0.2, length: 0.2), .init(text: "I", at: 0.45, length: 0.1),
            .init(text: "click", at: 0.6, length: 0.2), .init(text: "Upgrade,", at: 0.85, length: 0.3),
            .init(text: "the", at: 2.2, length: 0.1), .init(text: "popover", at: 2.35, length: 0.3),
            .init(text: "flashes.", at: 2.7, length: 0.3), .init(text: "Then", at: 3.1, length: 0.2),
            .init(text: "it", at: 3.35, length: 0.1), .init(text: "closes.", at: 3.5, length: 0.3),
        ]
        // You started at 1.2s, paused for a second, then it played on from 2.0s.
        let anchors: [VoiceNote.Anchor] = [.init(audio: 0, video: 1.2), .init(audio: 1, video: 2.0), .init(audio: 2, video: 2.0),
                                           .init(audio: 3, video: 3.0)]
        let phrases = VoiceNote.phrases(words, anchors: anchors)
        #expect(phrases.map(\.text) == ["When I click Upgrade,", "the popover flashes.", "Then it closes."])
        #expect(phrases.map(\.time) == [1.2, 2.0, 3.0])
        var edits = VideoEdits()
        edits.voice = phrases
        #expect(edits.transcript == "[1.2s] When I click Upgrade, [2.0s] the popover flashes. [3.0s] Then it closes.")

        Outside.makeInert()
        let voice = VoiceNote()
        await voice.start(playhead: { 0 }, done: { _ in Issue.record("never transcribes while inert") })
        #expect(voice.state == .off)
        #expect(voice.notice == VoiceNote.Notice.blocked)
        #expect(Outside.blocked.contains("microphone"))
    }

    // MARK: Signing

    @Test func micAndSpeechAreDeclaredForHardenedRuntime() throws {
        let resources = DevApp.root.appendingPathComponent("Resources")
        let info = try #require(NSDictionary(contentsOf: resources.appendingPathComponent("Info.plist")) as? [String: Any])
        for key in ["NSMicrophoneUsageDescription", "NSSpeechRecognitionUsageDescription"] {
            let text = try #require(info[key] as? String, "missing \(key)")
            #expect(text.contains("on this Mac") || text.contains("on-device"))
        }
        let entitlements = try #require(NSDictionary(contentsOf: resources.appendingPathComponent("Foveo.entitlements")) as? [String: Any])
        #expect(entitlements["com.apple.security.device.audio-input"] as? Bool == true)
        // Nothing that would weaken the Hardened Runtime or fail notarization.
        #expect(Set(entitlements.keys) == ["com.apple.security.device.audio-input"])
        for script in ["build.sh", "package-dmg.sh"] {
            let text = try String(contentsOf: DevApp.root.appendingPathComponent("scripts/\(script)"), encoding: .utf8)
            #expect(text.contains("--entitlements"), "\(script) signs the app without its entitlements")
        }
    }
}
