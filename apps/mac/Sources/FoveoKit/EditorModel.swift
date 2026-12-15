import AppKit
import Combine

/// The three stroke sizes in the toolbar, picked with the 1, 2 and 3 keys.
enum StrokeSize: Int, CaseIterable, Identifiable {
    case thin, medium, thick

    var id: Int { rawValue }

    /// Line width in points. The editor multiplies it by the screenshot's pixel scale.
    var width: CGFloat {
        switch self {
        case .thin: 2.5
        case .medium: 4.5
        case .thick: 8
        }
    }

    /// Size of the dot that stands for it in the toolbar.
    var dotDiameter: CGFloat {
        switch self {
        case .thin: 5
        case .medium: 8
        case .thick: 12
        }
    }

    var title: String {
        switch self {
        case .thin: "Thin"
        case .medium: "Medium"
        case .thick: "Thick"
        }
    }

    /// The number key that picks it.
    var key: String { String(rawValue + 1) }

    init?(key: String) {
        guard let size = StrokeSize.allCases.first(where: { $0.key == key }) else { return nil }
        self = size
    }
}

/// The screenshot being edited, the markup on it, the current tool settings and undo history.
@MainActor
final class EditorModel: ObservableObject, ViewportZooming {
    /// Older steps are dropped beyond this, to keep memory in check on long sessions.
    static let maxUndoSteps = 200

    let shot: Shot
    let base: CGImage
    let pixelScale: CGFloat
    var imageSize: CGSize { CGSize(width: base.width, height: base.height) }

    @Published var markup: Markup
    @Published var showsPins = true
    @Published var sending = false
    @Published var preparedSend: SendPopover.Session?
    @Published var isSendingDirect = false
    private var editingNote: UUID?
    @Published var tool: Tool = .arrow {
        didSet {
            if tool != .select { selection = nil }
            Log.editor.debug("tool name=\(self.tool.rawValue, privacy: .public)")
        }
    }
    @Published var color: RGBA = RGBA.palette[0]
    @Published var strokeSize: StrokeSize = .medium
    @Published var selection: UUID?
    /// How far the picture is zoomed and panned in the canvas. Only a view transform: it never touches
    /// the image, the markup or what is exported.
    @Published var viewport = Viewport()
    /// The canvas's size in points, kept up to date by the canvas so zoom and pan know where the edges are.
    var viewSize: CGSize = .zero
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false

    private var undoStack: [Markup] = []
    private var redoStack: [Markup] = []
    private var cancelledRedoStack: [Markup] = []
    private var droppedUndo: Markup?

    init?(shot: Shot) {
        guard let base = ImageFile.load(shot.url) else { return nil }
        self.shot = shot
        self.base = base
        self.pixelScale = ImageFile.pixelScale(shot.url)
        do { self.markup = try Markup.read(for: shot.url) ?? Markup() }
        catch { shot.flashFailed("Couldn’t load edits"); return nil }
    }

    func startPinning() {
        showsPins = true
        tool = .counter
    }

    func selectPin(_ id: UUID) {
        guard let i = index(of: id), markup.items[i].tool == .counter else { return }
        selection = id
        showsPins = true
    }

    func updateNote(_ id: UUID, text: String) {
        guard let i = index(of: id), markup.items[i].tool == .counter, markup.items[i].text != text else { return }
        if editingNote != id { checkpoint(); editingNote = id }
        markup.items[i].text = text
    }

    func endNoteEdit() { editingNote = nil }

    /// Ticks a pin off in the notes list, or back on.
    func toggleDone(_ id: UUID) {
        guard let i = index(of: id), markup.items[i].tool == .counter else { return }
        checkpoint()
        markup.items[i].done = markup.items[i].done == true ? nil : true
    }

    var strokeWidth: CGFloat { strokeSize.width * pixelScale }

    // Zoom

    /// Where the picture sits in a canvas of `size` at the current zoom and pan.
    func geometry(viewSize size: CGSize) -> CanvasGeometry {
        CanvasGeometry(
            imageSize: imageSize, pad: MarkupRenderer.padding(for: imageSize, markup.beautify),
            viewSize: size, pixelScale: pixelScale, zoom: viewport.zoom, pan: viewport.pan
        )
    }

    var viewportLayout: ViewportLayout { geometry(viewSize: viewSize).layout }
    var fitPercent: CGFloat { geometry(viewSize: viewSize).fitScale * pixelScale * 100 }
    func viewportMetricsChanged() { objectWillChange.send() }

    // Undo

    func checkpoint() {
        endNoteEdit()
        cancelledRedoStack = redoStack
        droppedUndo = nil
        undoStack.append(markup)
        if undoStack.count > EditorModel.maxUndoSteps {
            droppedUndo = undoStack.removeFirst()
            Log.editor.debug("undo.limit-reached steps=\(EditorModel.maxUndoSteps)")
        }
        redoStack.removeAll()
        updateFlags()
    }

    /// Throws away the last checkpoint when a gesture ended up doing nothing.
    func dropCheckpoint() {
        if let last = undoStack.popLast() { markup = last }
        if let droppedUndo { undoStack.insert(droppedUndo, at: 0) }
        droppedUndo = nil
        redoStack = cancelledRedoStack
        cancelledRedoStack = []
        updateFlags()
    }

    func undo() {
        endNoteEdit()
        guard let last = undoStack.popLast() else { return }
        cancelledRedoStack = []
        droppedUndo = nil
        ActivityLog.record(.editorUndo)
        redoStack.append(markup)
        markup = last
        selection = nil
        updateFlags()
        Log.editor.debug("undo remaining=\(self.undoStack.count)")
    }

    func redo() {
        endNoteEdit()
        guard let next = redoStack.popLast() else { return }
        cancelledRedoStack = []
        droppedUndo = nil
        undoStack.append(markup)
        markup = next
        selection = nil
        updateFlags()
        Log.editor.debug("redo remaining=\(self.redoStack.count)")
    }

    private func updateFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    // Items

    func index(of id: UUID?) -> Int? {
        guard let id else { return nil }
        return markup.items.firstIndex { $0.id == id }
    }

    var selected: Annotation? { index(of: selection).map { markup.items[$0] } }

    func pickColor(_ c: RGBA) {
        color = c
        if let i = index(of: selection), markup.items[i].tool != .redact {
            checkpoint()
            markup.items[i].color = c
        }
    }

    func pickSize(_ s: StrokeSize) {
        strokeSize = s
        if let i = index(of: selection) {
            checkpoint()
            markup.items[i].width = strokeWidth
        }
    }

    func deleteSelection() {
        guard let i = index(of: selection) else { return }
        checkpoint()
        let removed = markup.items.remove(at: i)
        if removed.tool == .counter { markup.numberPins() }
        selection = nil
        Log.editor.debug("delete tool=\(removed.tool.rawValue, privacy: .public)")
    }

    func nudgeSelection(_ d: CGPoint) {
        guard let i = index(of: selection) else { return }
        checkpoint()
        moveItem(at: i, by: d)
    }

    func moveItem(at i: Int, by delta: CGPoint) {
        markup.items[i].offset(by: delta)
        if markup.items[i].tool == .counter {
            let point = markup.items[i].start
            markup.items[i].points = [CGPoint(x: min(max(0, point.x), imageSize.width - 1),
                                              y: min(max(0, point.y), imageSize.height - 1))]
        }
    }

    func updateBeautify(checkpoint save: Bool = true, _ change: (inout Beautify) -> Void) {
        if save { checkpoint() }
        change(&markup.beautify)
    }

    func resetCrop() {
        guard markup.crop != nil else { return }
        checkpoint()
        markup.crop = nil
    }

    /// The crop from a drag between two image points, clamped to the image.
    func crop(from a: CGPoint, to b: CGPoint) {
        let full = CGRect(origin: .zero, size: imageSize)
        let rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
            .intersection(full)
        markup.crop = rect.isNull ? nil : rect
    }

    func clearAll() {
        guard !markup.items.isEmpty else { return }
        Log.editor.info("clear-all items=\(self.markup.items.count)")
        checkpoint()
        markup.items.removeAll()
        selection = nil
    }
}
