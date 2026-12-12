import AppKit

struct DesktopBatch: Encodable, Sendable {
    struct Capture: Encodable {
        let screenshotDataUrl: String
    }

    struct Pin: Codable, Equatable {
        let number: Int
        let note: String
        let captureIndex: Int
        let x: CGFloat
        let y: CGFloat
    }

    let source = "desktop"
    let appName: String
    let windowTitle: String
    let batchNote: String
    let targetId: String?
    let targetName: String?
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
        var total = 0
        for (index, input) in inputs.enumerated() {
            try autoreleasepool {
                let image = try Self.render(input, index: index, pins: &pins)
                guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                    throw BridgeError.image
                }
                guard png.count <= Self.pngLimit else { throw BridgeError.pngLimit }
                total += ((png.count + 2) / 3) * 4
                guard total < Self.requestLimit else { throw BridgeError.batchLimit }
                captures.append(Capture(screenshotDataUrl: "data:image/png;base64," + png.base64EncodedString()))
            }
        }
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
        let pad = MarkupRenderer.padding(for: CGSize(width: base.width, height: base.height), markup.beautify)
        for pin in baked + markup.items where pin.tool == .counter {
            pins.append(Pin(number: pin.number, note: pin.text, captureIndex: index, x: pin.start.x + pad, y: pin.start.y + pad))
        }
        if needsNewNumbers { markup.items.insert(contentsOf: baked, at: 0) }
        guard let image = MarkupRenderer.render(base: base, markup: markup) else { throw BridgeError.image }
        return image
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let json = try encoder.encode(self)
        guard json.count <= Self.requestLimit else { throw BridgeError.batchLimit }
        return json
    }
}
