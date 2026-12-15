import AppKit
import Combine

/// The editor's drawing surface: shows the screenshot with its markup and turns mouse and
/// keyboard input into annotations.
final class CanvasView: NSView, NSMenuItemValidation {
    /// Zoom and pan the canvas last drew with, so the floating note field follows when they change.
    private var shownViewport = Viewport()
    let model: EditorModel
    var onCopy: () -> Void = {}
    var onSend: () -> Void = {}
    var onDone: () -> Void = {}
    var onFlatten: () -> Void = {}

    /// The text annotation being typed into, and the field floating over it.
    struct TextEdit {
        let id: UUID
        let field: NSTextField
        /// Placed by this click, so an empty result undoes the placement instead of deleting.
        let isNew: Bool
        var removeButton: NSButton?
    }

    var textEdit: TextEdit?

    private var bag = Set<AnyCancellable>()
    private var drawingID: UUID?
    /// Where the current crop drag started, and the crop before it (to undo a click).
    private var cropping: (start: CGPoint, before: CGRect?)?
    private var moving: (id: UUID, last: CGPoint, moved: Bool)?

    /// Sizes in view points, so they feel the same at any zoom.
    private enum Metrics {
        /// How close a click has to be to grab an annotation.
        static let hitTolerance: CGFloat = 6
        /// Gap between the selection outline and the annotation.
        static let selectionOutset: CGFloat = 6
        /// Pen points closer together than this are skipped, which keeps strokes smooth.
        static let minFreehandSpacing: CGFloat = 1.5
        /// Shapes shorter than this when the mouse comes up were a click, not a drag, and are dropped.
        static let minShapeLength: CGFloat = 3
    }

    init(model: EditorModel) {
        self.model = model
        super.init(frame: .zero)
        model.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.needsDisplay = true
                    self.window?.invalidateCursorRects(for: self)
                    if self.model.viewport != self.shownViewport {
                        self.shownViewport = self.model.viewport
                        self.repositionTextField()
                    }
                }
            }
            .store(in: &bag)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    var geometry: CanvasGeometry { model.geometry(viewSize: bounds.size) }

    private func point(_ event: NSEvent) -> CGPoint {
        geometry.toImage(convert(event.locationInWindow, from: nil))
    }

    // Drawing

    override func draw(_ dirtyRect: NSRect) {
        // A zoomed picture runs past the view; keep it off the toolbar and status line.
        bounds.clip()
        MacChrome.canvasNS.setFill()
        bounds.fill()
        drawDots(in: dirtyRect)
        guard let cg = NSGraphicsContext.current?.cgContext else { return }

        let g = geometry
        let b = model.markup.beautify
        let imageRect = CGRect(x: g.pad, y: g.pad, width: g.imageSize.width, height: g.imageSize.height)

        cg.saveGState()
        cg.translateBy(x: g.contentOrigin.x, y: g.contentOrigin.y)
        cg.scaleBy(x: g.scale, y: g.scale)

        if b.enabled {
            MarkupRenderer.drawBeautifyBackdrop(canvas: CGRect(origin: .zero, size: g.contentSize), image: imageRect, b)
            let r = MarkupRenderer.corner(for: g.imageSize, b)
            NSBezierPath(roundedRect: imageRect, xRadius: r, yRadius: r).addClip()
        } else {
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.16)
            shadow.shadowBlurRadius = 14 / g.scale
            shadow.set()
            NSColor.black.setFill()
            imageRect.fill()
            NSGraphicsContext.restoreGraphicsState()
        }

        cg.translateBy(x: g.pad, y: g.pad)
        MarkupRenderer.drawBase(model.base, in: CGRect(origin: .zero, size: g.imageSize))
        MarkupRenderer.draw(model.markup.items, skipping: textEdit?.removeButton == nil ? textEdit?.id : nil)
        cg.restoreGState()

        if let crop = model.markup.crop {
            drawCrop(g.toView(crop), image: g.toView(CGRect(origin: .zero, size: g.imageSize)))
        }

        if let sel = model.selected, sel.id != textEdit?.id {
            let outset = -Metrics.selectionOutset
            let rect = g.toView(sel.bounds).insetBy(dx: outset, dy: outset)
            let path = sel.tool == .counter ? NSBezierPath(ovalIn: rect) : NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
            path.lineWidth = 1.5
            if sel.tool != .counter { path.setLineDash([5, 4], count: 2, phase: 0) }
            FoveoTheme.focus.setStroke()
            path.stroke()
        }
    }

    /// The calm dotted ground the capture floats on, on an 18pt grid.
    private func drawDots(in rect: NSRect) {
        let step: CGFloat = 18
        MacChrome.canvasDotNS.setFill()
        var y = (rect.minY / step).rounded(.down) * step + step / 2
        while y < rect.maxY {
            var x = (rect.minX / step).rounded(.down) * step + step / 2
            while x < rect.maxX {
                NSRect(x: x - 0.5, y: y - 0.5, width: 1, height: 1).fill()
                x += step
            }
            y += step
        }
    }

    /// Dims what the crop leaves out and frames what it keeps, with corner ticks like the HUD.
    private func drawCrop(_ crop: CGRect, image: CGRect) {
        let outside = NSBezierPath(rect: image)
        outside.append(NSBezierPath(rect: crop))
        outside.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.55).setFill()
        outside.fill()
        let frame = NSBezierPath(rect: crop.insetBy(dx: -0.5, dy: -0.5))
        frame.lineWidth = 1
        NSColor.white.withAlphaComponent(0.9).setStroke()
        frame.stroke()
        let tick = min(16, crop.width / 3, crop.height / 3)
        let corners = NSBezierPath()
        for (x, y, dx, dy) in [(crop.minX, crop.minY, 1.0, 1.0), (crop.maxX, crop.minY, -1.0, 1.0),
                               (crop.maxX, crop.maxY, -1.0, -1.0), (crop.minX, crop.maxY, 1.0, -1.0)] {
            corners.move(to: CGPoint(x: x + dx * tick, y: y))
            corners.line(to: CGPoint(x: x, y: y))
            corners.line(to: CGPoint(x: x, y: y + dy * tick))
        }
        corners.lineWidth = 3
        corners.lineCapStyle = .round
        NSColor.white.setStroke()
        corners.stroke()
    }

    override func resetCursorRects() {
        let cursor: NSCursor
        switch model.tool {
        case .select: cursor = .arrow
        case .text: cursor = .iBeam
        default: cursor = .crosshair
        }
        addCursorRect(bounds, cursor: cursor)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        model.viewSize = newSize
        // A smaller window can leave the zoomed picture out of reach; bring it back (after layout settles).
        DispatchQueue.main.async { [weak self] in self?.model.reclampViewport() }
        repositionTextField()
    }

    // Zoom: pinch, two-finger scroll, two-finger double-tap, and ⌘-scroll for a mouse.

    private func viewPoint(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    override func magnify(with event: NSEvent) { model.handleMagnify(event, at: viewPoint(event)) }

    override func smartMagnify(with event: NSEvent) { model.toggleSmartZoom(around: viewPoint(event)) }

    override func scrollWheel(with event: NSEvent) {
        if !model.handleScroll(event, at: viewPoint(event)) { super.scrollWheel(with: event) }
    }

    // Mouse

    private func topHit(_ p: CGPoint, only tool: Tool? = nil) -> Annotation? {
        let tolerance = Metrics.hitTolerance / geometry.scale
        return model.markup.items.reversed().first { a in
            (tool == nil || a.tool == tool) && a.hitTest(p, tolerance: tolerance)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if textEdit != nil { commitText() }
        window?.makeFirstResponder(self)
        let p = point(event)

        if event.modifierFlags.contains(.command), let hit = topHit(p) {
            beginMoving(hit, from: p)
        } else if let pin = topHit(p, only: .counter) {
            beginEditing(pin.id, isNew: false)
        } else if model.tool == .counter {
            guard CGRect(origin: .zero, size: model.imageSize).contains(p) else { return }
            model.checkpoint()
            let pin = Annotation(tool: .counter, points: [p], color: .coral, width: model.strokeWidth)
            model.markup.items.append(pin)
            model.markup.numberPins()
            beginEditing(pin.id, isNew: true)
        } else if model.tool == .text {
            placeText(at: p)
        } else if model.tool == .crop {
            model.selection = nil
            model.checkpoint()
            cropping = (p, model.markup.crop)
        } else {
            beginShape(at: p)
        }
    }

    /// Edits the text under the click, or starts a new one there.
    private func placeText(at p: CGPoint) {
        if let hit = topHit(p, only: .text) {
            beginEditing(hit.id, isNew: false)
            return
        }
        model.checkpoint()
        let a = Annotation(tool: .text, points: [p], color: model.color, width: model.strokeWidth)
        model.markup.items.append(a)
        beginEditing(a.id, isNew: true)
    }

    /// Starts a drag-drawn shape or freehand stroke at `p`.
    private func beginShape(at p: CGPoint) {
        model.checkpoint()
        let color = model.tool == .redact ? RGBA.redactFill : model.color
        let a = Annotation(tool: model.tool, points: [p, p], color: color, width: model.strokeWidth,
                           solid: model.tool == .redact ? true : nil)
        drawingID = a.id
        model.markup.items.append(a)
    }

    /// Selects `hit` and lets the drag that follows move it.
    private func beginMoving(_ hit: Annotation, from p: CGPoint) {
        model.selection = hit.id
        moving = (hit.id, p, false)
    }

    override func mouseDragged(with event: NSEvent) {
        let p = point(event)
        if let crop = cropping {
            let end = event.modifierFlags.contains(.shift) ? squareConstrained(from: crop.start, to: p) : p
            model.crop(from: crop.start, to: end)
        } else if let i = model.index(of: drawingID) {
            let a = model.markup.items[i]
            if a.tool.isFreehand {
                if let last = a.points.last, hypot(p.x - last.x, p.y - last.y) > Metrics.minFreehandSpacing / geometry.scale {
                    model.markup.items[i].points.append(p)
                }
            } else {
                let end = event.modifierFlags.contains(.shift) ? constrained(from: a.start, to: p, tool: a.tool) : p
                model.markup.items[i].points = [a.start, end]
            }
        } else if var m = moving, let i = model.index(of: m.id) {
            if !m.moved {
                model.checkpoint()
                m.moved = true
            }
            model.moveItem(at: i, by: CGPoint(x: p.x - m.last.x, y: p.y - m.last.y))
            m.last = p
            moving = m
        }
    }

    override func mouseUp(with event: NSEvent) {
        if let crop = cropping {
            let kept = model.markup.crop
            if kept == nil || kept!.width * geometry.scale < Metrics.minShapeLength
                || kept!.height * geometry.scale < Metrics.minShapeLength {
                model.markup.crop = crop.before
                model.dropCheckpoint()
            }
            cropping = nil
        }
        if let i = model.index(of: drawingID) {
            let a = model.markup.items[i]
            let tiny = a.tool.isFreehand
                ? a.points.count < 2
                : hypot(a.end.x - a.start.x, a.end.y - a.start.y) < Metrics.minShapeLength / geometry.scale
            if tiny { model.dropCheckpoint() }
        }
        drawingID = nil
        moving = nil
    }

    /// Holding ⇧: lines and arrows snap to 45°, everything else becomes a square.
    private func constrained(from s: CGPoint, to p: CGPoint, tool: Tool) -> CGPoint {
        guard tool == .arrow || tool == .line else { return squareConstrained(from: s, to: p) }
        let dx = p.x - s.x, dy = p.y - s.y
        let angle = (atan2(dy, dx) / (.pi / 4)).rounded() * (.pi / 4)
        let len = hypot(dx, dy)
        return CGPoint(x: s.x + cos(angle) * len, y: s.y + sin(angle) * len)
    }

    // Keyboard

    override func keyDown(with event: NSEvent) {
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        switch event.keyCode {
        case KeyCode.delete, KeyCode.forwardDelete:
            model.deleteSelection()
            return
        case KeyCode.escape:
            if model.selection != nil { model.selection = nil } else { onDone() }
            return
        case KeyCode.returnKey, KeyCode.enter:
            if flags.contains(.command) {
                if Outside.allows("send-to-ai") { onSend() }
            } else { onDone() }
            return
        default:
            let step: CGFloat = flags.contains(.shift) ? 10 : 1
            if model.selection != nil, let delta = nudge(for: event.keyCode, step: step) {
                model.nudgeSelection(delta)
                return
            }
        }

        guard flags.isDisjoint(with: [.command, .control, .option]) else {
            super.keyDown(with: event)
            return
        }
        if let tool = Tool.offered.first(where: { $0.key == key }) {
            model.tool = tool
            return
        }
        if let size = StrokeSize(key: key) {
            model.pickSize(size)
            return
        }
        super.keyDown(with: event)
    }

    /// How far an arrow key moves the selection, or nil for any other key.
    private func nudge(for keyCode: UInt16, step: CGFloat) -> CGPoint? {
        switch keyCode {
        case KeyCode.left: CGPoint(x: -step, y: 0)
        case KeyCode.right: CGPoint(x: step, y: 0)
        case KeyCode.down: CGPoint(x: 0, y: step)
        case KeyCode.up: CGPoint(x: 0, y: -step)
        default: nil
        }
    }

    @objc func undo(_ sender: Any?) { model.undo() }
    @objc func redo(_ sender: Any?) { model.redo() }
    @objc func copy(_ sender: Any?) { onCopy() }
    @objc func delete(_ sender: Any?) { model.deleteSelection() }

    // The Tools menu

    @objc func chooseTool(_ sender: Any?) {
        guard let raw = (sender as? NSMenuItem)?.representedObject as? String, let tool = Tool(rawValue: raw) else { return }
        commitText()
        model.tool = tool
    }
    @objc func resetCrop(_ sender: Any?) { commitText(); model.resetCrop() }

    // The View menu

    @objc func zoomIn(_ sender: Any?) { model.zoomIn() }
    @objc func zoomOut(_ sender: Any?) { model.zoomOut() }
    @objc func zoomToFit(_ sender: Any?) { model.zoomToFit() }
    @objc func zoomActualSize(_ sender: Any?) { model.zoomActualSize() }

    @objc func flattenEdits(_ sender: Any?) { onFlatten() }
    @objc func removeAllAnnotations(_ sender: Any?) { commitText(); model.clearAll() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)): return model.canUndo
        case #selector(redo(_:)): return model.canRedo
        case #selector(delete(_:)): return model.selection != nil
        case #selector(chooseTool(_:)):
            item.state = (item.representedObject as? String) == model.tool.rawValue ? .on : .off
            return true
        case #selector(zoomIn(_:)): return model.canZoomIn
        case #selector(zoomOut(_:)): return model.canZoomOut
        case #selector(zoomToFit(_:)): return model.canZoomToFit
        case #selector(zoomActualSize(_:)): return model.canZoomActualSize
        case #selector(resetCrop(_:)): return model.markup.crop != nil
        case #selector(flattenEdits(_:)): return model.markup.hasEditableMarks
        case #selector(removeAllAnnotations(_:)): return !model.markup.items.isEmpty
        default: return true
        }
    }
}
