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

        @MainActor init(_ shot: Shot) {
            url = shot.url
            let editor = EditorWindowController.currentModel(for: shot)
            edits = editor?.markup
            base = editor?.base
        }
    }

    init(_ inputs: [Input], note: String, target: BridgeTarget? = nil) throws {
        guard let first = inputs.first else { throw BridgeError.image }
        let usage = Usage.read(first.url)
        appName = usage.app ?? "Mac"
        windowTitle = usage.window ?? ""
        batchNote = note
        targetId = target?.id
        targetName = target?.name
        for (index, input) in inputs.enumerated() {
            try autoreleasepool {
                let image = try Self.render(input, index: index, pins: &pins)
                guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                    throw BridgeError.image
                }
                captures.append(Capture(png: png))
            }
        }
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
