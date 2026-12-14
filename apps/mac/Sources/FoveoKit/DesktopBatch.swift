import AppKit

struct DesktopBatch: Encodable, Sendable {
    struct Capture: Encodable {
        let png: Data
        var screenshotDataUrl: String { "data:image/png;base64," + png.base64EncodedString() }

        func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            try value.encode(["screenshotDataUrl": screenshotDataUrl])
        }
    }

    struct Pin: Codable, Equatable {
        let number: Int
        let note: String
        let captureIndex: Int
        /// Missing when a batch is re-queued from notes that never had a position (a Browser batch).
        var x: CGFloat?
        var y: CGFloat?
    }

    let source = "desktop"
    let appName: String
    let windowTitle: String
    let batchNote: String
    let targetId: String?
    let targetName: String?
    /// The page a re-queued Browser batch came from.
    var url: String?
    private(set) var captures: [Capture] = []
    private(set) var pins: [Pin] = []

    static let pngLimit = 18 * 1024 * 1024
    static let requestLimit = 24 * 1024 * 1024

    /// Read once at send time, including unsaved edits in any open editor.
    struct Input: Sendable {
        let url: URL
        let edits: Markup?
        let base: CGImage?

        var isVideo: Bool { ["mov", "mp4", "m4v"].contains(url.pathExtension.lowercased()) }

        @MainActor init(_ shot: Shot) {
            url = shot.url
            if shot.isVideo {
                edits = VideoEditorModel.current(for: shot).map { Markup(video: $0.edits) }
                base = nil
            } else {
                let editor = EditorWindowController.currentModel(for: shot)
                edits = editor?.markup
                base = editor?.base
            }
        }

        /// The edits a send would use: an open editor's, else the saved ones.
        @MainActor static func currentEdits(for shot: Shot) -> Markup? {
            let input = Input(shot)
            return input.edits ?? Markup.load(for: shot.url)
        }
    }

    init(_ inputs: [Input], note: String, target: BridgeTarget? = nil) throws {
        guard let first = inputs.first else { throw BridgeError.image }
        let usage = Usage.read(first.url)
        appName = usage.app ?? "Mac"
        targetId = target?.id
        targetName = target?.name
        var recordings: [(summary: String, duration: Double)] = []
        var frames: [Capture] = []
        var marks: [Pin] = []
        for input in inputs {
            if input.isVideo {
                let video = try Self.renderVideo(input, firstCapture: frames.count, pins: &marks)
                recordings.append((video.summary, video.duration))
                frames += video.pngs.map(Capture.init)
                continue
            }
            try autoreleasepool {
                let image = try Self.render(input, index: frames.count, pins: &marks)
                guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                    throw BridgeError.image
                }
                frames.append(Capture(png: png))
            }
        }
        captures = frames
        pins = marks
        // A recording sent on its own is titled by what it is, so the Inbox and agents can tell it apart.
        if let window = usage.window?.nilIfBlank {
            windowTitle = window
        } else if first.isVideo, let length = recordings.first?.duration {
            windowTitle = "Screen recording · \(VideoEdits.stamp(length))"
        } else {
            windowTitle = ""
        }
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        batchNote = recordings.isEmpty ? note
            : (recordings.map(\.summary) + (trimmed.isEmpty ? [] : ["Note: \(trimmed)"])).joined(separator: "\n\n")
    }

    /// A recording becomes its sent keyframes, in time order. Redactions are burned into every frame and
    /// each pin into its own frame; pin notes carry their moment ("[2.1s] …"). If the keyframes were never
    /// picked (sent straight from the stack) the smart keyframes are picked now.
    static func renderVideo(_ input: Input, firstCapture: Int, pins: inout [Pin]) throws
        -> (pngs: [Data], summary: String, duration: Double) {
        var edits: VideoEdits
        do { edits = try (input.edits ?? Markup.read(for: input.url))?.video ?? VideoEdits() }
        catch { throw BridgeError.image }
        let clip = try VideoFrames.clipNow(input.url)
        if edits.needsKeyframes { edits.merge(keyframes: try VideoFrames.keyframes(input.url, duration: clip.duration)) }
        var pngs: [Data] = []
        for (offset, frame) in edits.sentFrames.enumerated() {
            try autoreleasepool {
                let base = try VideoFrames.image(input.url, at: frame.time)
                let image = try renderFrame(base, edits: edits, frame: frame, captureIndex: firstCapture + offset, pins: &pins)
                guard let png = VideoFrames.png(image), png.count <= pngLimit else { throw BridgeError.image }
                pngs.append(png)
            }
        }
        guard !pngs.isEmpty else { throw BridgeError.image }
        return (pngs, edits.summary(duration: clip.duration, firstFrame: firstCapture + 1), clip.duration)
    }

    /// One keyframe with every redaction and this frame's pins drawn in.
    static func renderFrame(_ base: CGImage, edits: VideoEdits, frame: VideoEdits.Frame, captureIndex: Int,
                            pins: inout [Pin]) throws -> CGImage {
        let w = CGFloat(base.width), h = CGFloat(base.height)
        var markup = Markup()
        markup.items = edits.redactions.map { box in
            Annotation(tool: .redact, points: [CGPoint(x: box.x * w, y: box.y * h),
                                               CGPoint(x: (box.x + box.width) * w, y: (box.y + box.height) * h)],
                       color: .redactFill, width: 4)
        }
        let scale = max(1, max(w, h) / VideoEdits.exportLongEdge)
        for pin in edits.pins(on: frame) {
            let number = pins.count + 1
            let point = CGPoint(x: (pin.x * w).rounded(), y: (pin.y * h).rounded())
            let note = pin.note.trimmingCharacters(in: .whitespacesAndNewlines)
            markup.items.append(Annotation(tool: .counter, points: [point], color: .coral,
                                           width: StrokeSize.medium.width * scale, text: note, number: number))
            pins.append(Pin(number: number, note: "[\(VideoEdits.stamp(pin.time))] \(note)".trimmingCharacters(in: .whitespaces),
                            captureIndex: captureIndex, x: point.x, y: point.y))
        }
        guard let image = MarkupRenderer.render(base: base, markup: markup) else { throw BridgeError.image }
        return image
    }

    /// Re-queue an existing batch from its stored screenshot and notes, e.g. a Browser batch sent
    /// again from the Inbox. The screenshot already carries its pins, so notes keep their numbers.
    init(resending png: Data, appName: String, windowTitle: String, url: String?, note: String,
         pins notes: [(number: Int, note: String)], target: BridgeTarget? = nil) throws {
        guard png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else { throw BridgeError.image }
        self.appName = appName
        self.windowTitle = windowTitle
        self.url = url
        batchNote = note
        targetId = target?.id
        targetName = target?.name
        captures = [Capture(png: png)]
        pins = notes.map { Pin(number: $0.number, note: $0.note, captureIndex: 0) }
    }

    /// Render the same marks for the clipboard and the bridge. Never fall back to an unredacted
    /// original if the saved edits could not be decoded.
    static func render(_ input: Input, index: Int, pins: inout [Pin]) throws -> CGImage {
        guard let base = input.base ?? ImageFile.load(input.url) else { throw BridgeError.image }
        var markup: Markup
        do { markup = try input.edits ?? Markup.read(for: input.url) ?? Markup() }
        catch { throw BridgeError.image }
        // Only a batch that shifts an already baked number needs to repaint its badge.
        var baked = markup.flattenedPins ?? []
        let needsNewNumbers = !pins.isEmpty
        if needsNewNumbers {
            for i in baked.indices { baked[i].number = pins.count + i + 1 }
        }
        markup.numberPins(startingAt: pins.count + 1)
        let shift = markup.exportOffset(imageSize: CGSize(width: base.width, height: base.height))
        for pin in baked + markup.items where pin.tool == .counter {
            pins.append(Pin(number: pin.number, note: pin.text, captureIndex: index,
                            x: pin.start.x + shift.x, y: pin.start.y + shift.y))
        }
        guard let image = MarkupRenderer.render(base: base, markup: markup, renumbering: needsNewNumbers ? baked : []) else {
            throw BridgeError.image
        }
        return image
    }

    // The HTTP envelope limits do not apply to a local image or pasteboard.
    func encoded() throws -> Data {
        var total = 0
        for capture in captures {
            guard capture.png.count <= Self.pngLimit else { throw BridgeError.pngLimit }
            total += ((capture.png.count + 2) / 3) * 4
            guard total < Self.requestLimit else { throw BridgeError.batchLimit }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let json = try encoder.encode(self)
        guard json.count <= Self.requestLimit else { throw BridgeError.batchLimit }
        return json
    }
}
