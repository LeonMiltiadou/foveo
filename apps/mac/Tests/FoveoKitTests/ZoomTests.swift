import AppKit
import CoreGraphics
import SwiftUI
import Testing
@testable import FoveoKit

private func near(_ a: CGPoint, _ b: CGPoint, _ tolerance: CGFloat = 0.0001) -> Bool {
    abs(a.x - b.x) < tolerance && abs(a.y - b.y) < tolerance
}

@MainActor
private func still(_ folder: TempFolder, _ name: String = "shot.png", size: CGSize = CGSize(width: 1440, height: 900),
                   pixelScale: CGFloat = 1) throws -> Shot {
    let url = folder.url.appendingPathComponent(name)
    let page = try ProofPage.render(.checkout, size: size)
    try ImageFile.writePNG(page, to: url, pixelScale: pixelScale)
    return Shot(url: url)
}

/// Zoom and pan are only ever a view transform of the picture: these check the maths and the editors' state.
@Suite struct CanvasZoomGeometryTests {
    /// A 2000×1000 Retina capture in a 1056×556 view: it fits at 0.5 points per pixel, which is its real size.
    func geometry(zoom: CGFloat = 1, pan: CGPoint = .zero, pad: CGFloat = 0, view: CGSize = CGSize(width: 1056, height: 556),
                  image: CGSize = CGSize(width: 2000, height: 1000)) -> CanvasGeometry {
        CanvasGeometry(imageSize: image, pad: pad, viewSize: view, pixelScale: 2, zoom: zoom, pan: pan)
    }

    @Test func fitIsUnchangedByZoomOne() {
        let g = geometry()
        #expect(g.scale == g.fitScale && g.viewport == Viewport())
        // Pan means nothing at Fit, so it can never push the picture off centre.
        let panned = geometry(pan: CGPoint(x: 300, y: -200))
        #expect(panned.contentOrigin == g.contentOrigin && panned.scale == g.scale)
    }

    @Test func viewAndImagePointsAreExactInverses() {
        let pans = [CGPoint.zero, CGPoint(x: 120, y: -80), CGPoint(x: -4000, y: 4000)]
        let cases = [1.0, 2.5, 6.0].flatMap { zoom in pans.flatMap { pan in [0, 90].map { (CGFloat(zoom), pan, CGFloat($0)) } } }
        for (zoom, pan, pad) in cases {
            let g = geometry(zoom: zoom, pan: pan, pad: pad)
            for p in [CGPoint(x: 0, y: 0), CGPoint(x: 1234.5, y: 987.25), CGPoint(x: 1999, y: 999)] {
                #expect(near(g.toImage(g.toView(p)), p, 0.001), "zoom \(zoom) pan \(pan) pad \(pad)")
            }
            for v in [CGPoint(x: 10, y: 20), CGPoint(x: 528, y: 278), CGPoint(x: 1040, y: 540)] {
                #expect(near(g.toView(g.toImage(v)), v, 0.001), "zoom \(zoom) pan \(pan) pad \(pad)")
            }
            let rect = CGRect(x: 100, y: 50, width: 400, height: 300)
            let view = g.toView(rect)
            #expect(abs(view.width - rect.width * g.scale) < 0.0001 && near(view.origin, g.toView(rect.origin)))
        }
    }

    @Test func zoomScalesFitScale() {
        let g = geometry(zoom: 2.5)
        #expect(abs(g.scale - g.fitScale * 2.5) < 0.0001)
        let big = geometry(zoom: 100)
        #expect(abs(big.viewport.zoom - 8) < 0.0001, "zoom never goes past 8x Fit")
    }

    @Test func panStopsWhereThePictureIsStillInReach() {
        let view = CGSize(width: 1056, height: 556)
        for pan in [CGPoint(x: 99999, y: 99999), CGPoint(x: -99999, y: -99999)] {
            let g = geometry(zoom: 6, pan: pan, view: view)
            let size = CGSize(width: g.contentSize.width * g.scale, height: g.contentSize.height * g.scale)
            let origin = g.contentOrigin
            // The picture's far edge can come in no further than the inset from the opposite window edge.
            #expect(origin.x <= CanvasGeometry.inset + 0.001 && origin.x + size.width >= view.width - CanvasGeometry.inset - 0.001)
            #expect(origin.y <= CanvasGeometry.inset + 0.001 && origin.y + size.height >= view.height - CanvasGeometry.inset - 0.001)
        }
        // A picture that's wider than the view but not taller stays centred on the axis that fits.
        let wide = geometry(zoom: 4, pan: CGPoint(x: 0, y: 500), view: CGSize(width: 400, height: 2000), image: CGSize(width: 800, height: 100))
        #expect(wide.viewport.pan.y == 0)
    }

    @Test func zoomingAroundAPointKeepsThePixelUnderIt() {
        let base = geometry()
        let anchor = CGPoint(x: 700, y: 180)
        let under = base.toImage(anchor)
        var viewport = Viewport()
        for target in [1.5, 2.5, 6, 3, 1.8] as [CGFloat] {
            viewport = viewport.zoomed(to: target, around: anchor, in: base.layout)
            let g = geometry(zoom: viewport.zoom, pan: viewport.pan)
            #expect(abs(viewport.zoom - target) < 0.0001)
            #expect(near(g.toView(under), anchor, 0.001), "the pixel under the pointer moved at \(target)x")
        }
    }

    @Test func zoomingAroundTheMiddleStaysCentred() {
        let g = geometry()
        let zoomed = Viewport().zoomed(to: 2.5, around: CGPoint(x: g.viewSize.width / 2, y: g.viewSize.height / 2), in: g.layout)
        #expect(zoomed.pan == .zero)
    }

    @Test func pinchingOutPastFitLandsExactlyOnFit() {
        let g = geometry()
        let anchor = CGPoint(x: 900, y: 400)
        var viewport = Viewport().zoomed(to: 6, around: anchor, in: g.layout)
        #expect(viewport.pan != .zero)
        viewport = viewport.zoomed(to: 0.2, around: anchor, in: g.layout)
        #expect(viewport == Viewport(), "Fit has zoom 1 and no pan, with no drift left over")
        // A pinch that stops just short of Fit snaps to it rather than leaving a sliver of zoom.
        let near = Viewport().zoomed(to: 3, around: anchor, in: g.layout).zoomed(to: 1.01, around: anchor, in: g.layout)
        #expect(near == Viewport())
        // But pinching in from Fit starts at once, with tiny steps.
        let first = Viewport().zoomed(to: 1.004, around: anchor, in: g.layout)
        #expect(first.zoom > 1)
    }

    @Test func actualSizeShowsOneImagePixelPerScreenPixel() {
        let g = geometry()
        #expect(abs(g.layout.actualZoom - 1) < 0.0001, "this capture already fits at its real size")
        // A bigger capture is shrunk to fit; Actual Size brings it back to one pixel per screen pixel.
        let large = geometry(image: CGSize(width: 4000, height: 2000))
        let actual = large.layout.actualZoom
        #expect(abs(actual - 2) < 0.0001)
        let at = geometry(zoom: actual, image: CGSize(width: 4000, height: 2000))
        #expect(abs(at.scale * 2 - 1) < 0.0001)
        // Even when that takes more than 8x Fit, it can be reached.
        let huge = geometry(image: CGSize(width: 40000, height: 20000))
        #expect(huge.layout.actualZoom > 8)
        let hugeActual = geometry(zoom: huge.layout.actualZoom, image: CGSize(width: 40000, height: 20000))
        #expect(abs(hugeActual.viewport.zoom - huge.layout.actualZoom) < 0.0001)
    }

    @Test func shrinkingTheWindowKeepsThePictureInReach() {
        let roomy = CGSize(width: 1400, height: 900)
        var g = geometry(view: roomy)
        let viewport = Viewport().zoomed(to: 4, around: CGPoint(x: 1300, y: 100), in: g.layout)
        // Tiled to half a small laptop screen.
        g = geometry(zoom: viewport.zoom, pan: viewport.pan, view: CGSize(width: 700, height: 420))
        let size = CGSize(width: g.contentSize.width * g.scale, height: g.contentSize.height * g.scale)
        #expect(g.contentOrigin.x <= CanvasGeometry.inset + 0.001)
        #expect(g.contentOrigin.x + size.width >= 700 - CanvasGeometry.inset - 0.001)
        #expect(g.contentOrigin.y <= CanvasGeometry.inset + 0.001)
        #expect(g.contentOrigin.y + size.height >= 420 - CanvasGeometry.inset - 0.001)
        // Nothing left to pan once everything fits again.
        #expect(geometry(zoom: 1, pan: CGPoint(x: 50, y: 50), view: roomy).contentOrigin == geometry(view: roomy).contentOrigin)
    }

    @Test func nonsenseNeverEscapes() {
        let g = geometry(zoom: .nan, pan: CGPoint(x: CGFloat.infinity, y: 0))
        #expect(g.viewport == Viewport() && g.scale == g.fitScale)
    }
}

@MainActor
@Suite struct EditorZoomModelTests {
    func editor(size: CGSize = CGSize(width: 1440, height: 900), view: CGSize = CGSize(width: 1000, height: 640)) throws -> (EditorModel, TempFolder) {
        Outside.makeInert()
        let folder = try TempFolder()
        let model = try #require(EditorModel(shot: try still(folder, size: size)))
        model.viewSize = view
        return (model, folder)
    }

    @Test func startsAtFit() throws {
        let (model, _) = try editor()
        #expect(model.zoomLevel == 1 && !model.isZoomed && model.zoomLabel == "Fit")
        #expect(model.viewport == Viewport())
        #expect(model.canZoomIn && !model.canZoomOut && !model.canZoomToFit)
    }

    @Test func zoomInAndOutStepAndSnapBackToFit() throws {
        let (model, _) = try editor()
        model.zoomIn()
        #expect(abs(model.zoomLevel - Viewport.step) < 0.0001 && model.isZoomed)
        #expect(model.canZoomOut && model.canZoomToFit)
        model.zoomIn()
        model.zoomIn()
        let three = pow(Viewport.step, 3)
        #expect(abs(model.zoomLevel - three) < 0.0001)
        model.zoomOut(); model.zoomOut(); model.zoomOut()
        #expect(model.viewport == Viewport(), "back to Fit with nothing left over")
        model.zoomOut()
        #expect(model.viewport == Viewport(), "zooming out of Fit stays on Fit")
    }

    @Test func zoomStopsAtEightTimesFit() throws {
        let (model, _) = try editor()
        for _ in 0..<30 { model.zoomIn() }
        #expect(abs(model.zoomLevel - ViewportLayout.maxZoom) < 0.0001 && !model.canZoomIn)
        model.zoom(by: 3)
        #expect(abs(model.zoomLevel - 8) < 0.0001)
    }

    @Test func zoomToFitResetsZoomAndPan() throws {
        let (model, _) = try editor()
        model.setZoom(5, around: CGPoint(x: 900, y: 100))
        model.pan(by: CGPoint(x: 40, y: 30))
        #expect(model.viewport.pan != .zero)
        model.zoomToFit()
        #expect(model.viewport == Viewport() && !model.canZoomToFit)
    }

    @Test func actualSizeUsesTheCapturesRealPixels() throws {
        // A 3000×1800 capture at 1 pixel per point, shown in 1000 points: Fit is a third of real size.
        let (model, _) = try editor(size: CGSize(width: 3000, height: 1800), view: CGSize(width: 1056, height: 700))
        let fit = model.fitPercent
        #expect(fit > 30 && fit < 36, "Fit shows about a third of real size")
        model.zoomActualSize()
        #expect(model.zoomLabel == "100%")
        #expect(!model.canZoomActualSize && model.canZoomToFit)
        model.zoomToFit()
        #expect(model.zoomLabel == "Fit" && model.canZoomActualSize)
    }

    @Test func actualSizeIsExactEvenWhenItIsJustPastFit() throws {
        // A 1000×500 capture at 1 pixel per point in a 1046×556 canvas: Actual Size is about 1.01x Fit.
        let (model, _) = try editor(size: CGSize(width: 1000, height: 500), view: CGSize(width: 1046, height: 556))
        let actual = model.viewportLayout.actualZoom
        #expect(actual > 1 && actual < Viewport.fitSnap)
        model.zoomActualSize()
        #expect(abs(model.zoomLevel - actual) < 0.0001 && model.zoomLabel == "100%")
        // From further in, one press gets there too; it isn't mistaken for a pinch back to Fit.
        model.setZoom(2)
        model.zoomActualSize()
        #expect(abs(model.zoomLevel - actual) < 0.0001)
        model.zoomOut()
        #expect(model.viewport == Viewport(), "an ordinary zoom-out near Fit still lands on Fit")
    }

    @Test func aResizeTellsTheZoomControlToLookAgain() throws {
        let (model, _) = try editor()
        model.setZoom(2)
        var changes = 0
        let watch = model.objectWillChange.sink { changes += 1 }
        defer { watch.cancel() }
        let before = model.zoomLabel
        // Zoom and pan stay valid, but Fit is now a different size, so the percentage is too.
        model.viewSize = CGSize(width: 1200, height: 800)
        model.reclampViewport()
        #expect(changes > 0)
        #expect(model.zoomLabel != before)
    }

    @Test func zoomLabelReadsAsAPercentageOfRealSize() throws {
        let (model, _) = try editor(size: CGSize(width: 3000, height: 1800), view: CGSize(width: 1056, height: 700))
        model.setZoom(2)
        #expect(model.zoomLabel == "\(Int((model.fitPercent * 2).rounded()))%")
    }

    @Test func panMovesOnlyWhenZoomedIn() throws {
        let (model, _) = try editor()
        model.pan(by: CGPoint(x: 80, y: 80))
        #expect(model.viewport == Viewport(), "at Fit there is nothing to pan")
        model.setZoom(4)
        model.pan(by: CGPoint(x: -60, y: 25))
        #expect(model.viewport.pan == CGPoint(x: -60, y: 25))
        model.pan(by: CGPoint(x: -1e6, y: 1e6))
        let geometry = model.geometry(viewSize: model.viewSize)
        #expect(model.viewport.pan.x >= -geometry.layout.fitSize.width * 4 && abs(model.viewport.pan.y) < 1e6)
    }

    @Test func resizingTheWindowKeepsTheViewportInside() throws {
        let (model, _) = try editor(view: CGSize(width: 1400, height: 900))
        model.setZoom(4, around: CGPoint(x: 1350, y: 60))
        model.viewSize = CGSize(width: 700, height: 420)
        model.reclampViewport()
        let g = model.geometry(viewSize: model.viewSize)
        #expect(model.viewport == g.viewport, "what's stored is what's shown")
        #expect(g.contentOrigin.x <= CanvasGeometry.inset + 0.001)
        // Back to a window where everything fits: no pan left behind.
        model.zoomToFit()
        model.viewSize = CGSize(width: 1400, height: 900)
        model.reclampViewport()
        #expect(model.viewport == Viewport())
    }

    @Test func zoomingNeverChangesWhatIsExported() throws {
        let (model, folder) = try editor()
        model.markup.items.append(Annotation(tool: .counter, points: [CGPoint(x: 700, y: 300)], color: .coral,
                                             width: model.strokeWidth, text: "Clips here", number: 1))
        model.markup.items.append(Annotation(tool: .rect, points: [CGPoint(x: 100, y: 100), CGPoint(x: 400, y: 260)],
                                             color: .coral, width: model.strokeWidth))
        model.markup.numberPins()
        #expect(model.shot.setMarkup(model.markup))

        let before = try #require(MarkupRenderer.render(base: model.base, markup: model.markup))
        let batchBefore = try DesktopBatch([.init(model.shot)], note: "")
        let itemsBefore = model.markup.items
        _ = folder

        model.setZoom(6, around: CGPoint(x: 800, y: 120))
        model.pan(by: CGPoint(x: -200, y: 90))
        model.zoomIn()
        model.zoomActualSize()
        model.setZoom(3, around: CGPoint(x: 20, y: 600))

        let after = try #require(MarkupRenderer.render(base: model.base, markup: model.markup))
        let batchAfter = try DesktopBatch([.init(model.shot)], note: "")
        #expect(after.width == before.width && after.height == before.height && after.width == 1440 && after.height == 900)
        #expect(model.markup.items == itemsBefore, "pins and shapes stay where they were, in image pixels")
        #expect(batchAfter.pins == batchBefore.pins && batchAfter.pins.first?.x == 700 && batchAfter.pins.first?.y == 300)
        #expect(batchAfter.captures.map(\.png) == batchBefore.captures.map(\.png))
        #expect(model.imageSize == CGSize(width: 1440, height: 900))
    }

    @Test func thePixelUnderThePointerIsTheOneTheMarkGoesOn() throws {
        // Dropping a pin means converting the click through the geometry at the current zoom and pan.
        let (model, _) = try editor()
        let anchor = CGPoint(x: 640, y: 210)
        let before = model.geometry(viewSize: model.viewSize).toImage(anchor)
        for z in [2.5, 6] as [CGFloat] {
            model.setZoom(z, around: anchor)
            let now = model.geometry(viewSize: model.viewSize).toImage(anchor)
            #expect(near(now, before, 0.01), "zoom \(z): the image point under the pointer changed")
        }
        model.pan(by: CGPoint(x: -120, y: 60))
        let g = model.geometry(viewSize: model.viewSize)
        let click = CGPoint(x: 333, y: 222)
        #expect(near(g.toView(g.toImage(click)), click, 0.001))
    }
}

@MainActor
@Suite struct CanvasZoomViewTests {
    func canvas(size: CGSize = CGSize(width: 1000, height: 640)) throws -> (CanvasView, EditorModel, TempFolder) {
        Outside.makeInert()
        let folder = try TempFolder()
        let model = try #require(EditorModel(shot: try still(folder)))
        let canvas = CanvasView(model: model)
        canvas.setFrameSize(size)
        return (canvas, model, folder)
    }

    private func scroll(_ dx: Int32, _ dy: Int32, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0))
        cg.flags = CGEventFlags(rawValue: UInt64(flags.rawValue))
        return try #require(NSEvent(cgEvent: cg))
    }

    @Test func canvasKnowsItsSizeAndDrawsThroughTheModelsZoom() throws {
        let (canvas, model, _) = try canvas()
        #expect(model.viewSize == CGSize(width: 1000, height: 640))
        model.setZoom(3, around: CGPoint(x: 300, y: 200))
        #expect(canvas.geometry.zoom == 3 && canvas.geometry.pan == model.viewport.pan)
        #expect(canvas.geometry.scale == canvas.geometry.fitScale * 3)
    }

    @Test func viewMenuActionsZoomAndEnableAccurately() throws {
        let (canvas, model, _) = try canvas()
        let items = MainMenu.viewMenu().items
        func item(_ action: Selector) -> NSMenuItem { items.first { $0.action == action && !$0.isHidden }! }
        let zoomIn = item(#selector(ZoomActions.zoomIn(_:)))
        let zoomOut = item(#selector(ZoomActions.zoomOut(_:)))
        let fit = item(#selector(ZoomActions.zoomToFit(_:)))
        let actual = item(#selector(ZoomActions.zoomActualSize(_:)))

        #expect(canvas.validateMenuItem(zoomIn) && !canvas.validateMenuItem(zoomOut) && !canvas.validateMenuItem(fit))
        #expect(canvas.validateMenuItem(actual), "this capture is shrunk to fit, so Actual Size has somewhere to go")
        canvas.zoomActualSize(nil)
        #expect(!canvas.validateMenuItem(actual) && canvas.validateMenuItem(fit))
        canvas.zoomToFit(nil)
        canvas.zoomIn(nil)
        #expect(model.isZoomed)
        #expect(canvas.validateMenuItem(zoomOut) && canvas.validateMenuItem(fit) && canvas.validateMenuItem(actual))
        canvas.zoomOut(nil)
        #expect(!model.isZoomed)
        canvas.zoomIn(nil)
        canvas.zoomToFit(nil)
        #expect(model.viewport == Viewport())
        for _ in 0..<20 { canvas.zoomIn(nil) }
        #expect(!canvas.validateMenuItem(zoomIn))
    }

    @Test func twoFingerScrollPansWhenZoomedAndIsIgnoredAtFit() throws {
        let (canvas, model, _) = try canvas()
        let flat = model.viewport
        canvas.scrollWheel(with: try scroll(0, -30))
        #expect(model.viewport == flat, "at Fit nothing moves")
        model.setZoom(4)
        let start = model.viewport.pan
        canvas.scrollWheel(with: try scroll(-20, -30))
        #expect(model.viewport.pan.x != start.x || model.viewport.pan.y != start.y)
        #expect(model.zoomLevel == 4, "panning never changes zoom")
    }

    @Test func commandScrollZoomsForAMouse() throws {
        let (canvas, model, _) = try canvas()
        canvas.scrollWheel(with: try scroll(0, 40, flags: .command))
        #expect(model.isZoomed, "⌘ and scroll up zooms in")
        let zoomed = model.zoomLevel
        canvas.scrollWheel(with: try scroll(0, -40, flags: .command))
        #expect(model.zoomLevel < zoomed)
    }

    @Test func theFloatingNoteFollowsTheZoom() throws {
        let (canvas, model, _) = try canvas()
        model.tool = .counter
        let note = Annotation(tool: .counter, points: [CGPoint(x: 500, y: 300)], color: .coral, width: 4, number: 1)
        model.markup.items.append(note)
        canvas.beginEditing(note.id, isNew: true)
        let edit = try #require(canvas.textEdit)
        let atFit = edit.field.frame
        model.setZoom(3, around: CGPoint(x: 500, y: 320))
        canvas.repositionTextField()
        let zoomedFrame = edit.field.frame
        #expect(zoomedFrame != atFit)
        let g = canvas.geometry
        let pin = g.toView(CGPoint(x: 500, y: 300))
        #expect(abs(zoomedFrame.midX - pin.x) < 200, "the note sits by its pin at any zoom")
        canvas.commitText()
    }

    @Test func windowFallbackZoomsWhileTypingInASideNote() throws {
        Outside.makeInert()
        let folder = try TempFolder()
        let model = try #require(EditorModel(shot: try still(folder)))
        let controller = EditorWindowController(model: model)
        let window = try #require(controller.window as? FoveoWindow)
        model.viewSize = CGSize(width: 900, height: 600)
        let field = NSTextField(string: "note")
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        // The canvas isn't in the chain, so the window answers for it.
        #expect(NSApp.target(forAction: #selector(ZoomActions.zoomIn(_:)), to: nil, from: nil) != nil || window.responds(to: #selector(ZoomActions.zoomIn(_:))))
        window.zoomIn(nil)
        #expect(model.isZoomed)
        let item = NSMenuItem(title: "Zoom Out", action: #selector(ZoomActions.zoomOut(_:)), keyEquivalent: "")
        #expect(window.validateMenuItem(item))
        window.zoomToFit(nil)
        #expect(!window.validateMenuItem(item))
        window.close()
    }
}

@MainActor
@Suite struct VideoZoomTests {
    func editor() async throws -> (VideoEditorModel, TempFolder) {
        Outside.makeInert()
        let folder = try TempFolder()
        let url = folder.url.appendingPathComponent("Screen Recording.mov")
        try SyntheticMovie.scenes(url, size: CGSize(width: 1280, height: 720))
        let model = VideoEditorModel(shot: Shot(url: url))
        model.attach()
        await model.load()
        model.viewSize = CGSize(width: 820, height: 420)
        return (model, folder)
    }

    @Test func startsAtFitAndStepsThroughTheSameStates() async throws {
        let (model, _) = try await editor()
        defer { model.detach() }
        #expect(model.viewport == Viewport() && model.zoomLabel == "Fit" && !model.canZoomOut)
        model.zoomIn()
        #expect(model.isZoomed && model.canZoomOut && model.canZoomToFit)
        model.zoomIn(); model.zoomIn(); model.zoomIn(); model.zoomIn(); model.zoomIn(); model.zoomIn(); model.zoomIn()
        model.zoomIn(); model.zoomIn(); model.zoomIn(); model.zoomIn()
        #expect(abs(model.zoomLevel - 8) < 0.0001 && !model.canZoomIn)
        model.zoomToFit()
        #expect(model.viewport == Viewport())
        model.setZoom(0.3)
        #expect(model.viewport == Viewport(), "zooming out past Fit clamps to Fit")
    }

    @Test func fitIsTheLargestFrameThatFitsAndZoomScalesIt() async throws {
        let (model, _) = try await editor()
        defer { model.detach() }
        let fit = VideoEditorModel.fit(aspect: model.aspect, in: model.viewSize)
        #expect(fit.height == 420 && abs(fit.width - 420 * 16 / 9) <= 1)
        #expect(model.viewportLayout.fitSize == fit.size)
        #expect(model.fitPercent > 0)
        // In a small window the recording is shrunk, and Actual Size shows it at one pixel per screen pixel.
        model.viewSize = CGSize(width: 400, height: 220)
        model.zoomActualSize()
        #expect(model.zoomLabel == "100%" && model.isZoomed)
    }

    @Test func zoomSurvivesSwitchingKeyframes() async throws {
        let (model, _) = try await editor()
        defer { model.detach() }
        model.setZoom(4, around: CGPoint(x: 700, y: 100))
        model.pan(by: CGPoint(x: -30, y: 20))
        let viewport = model.viewport
        for frame in model.edits.frames.prefix(3) {
            model.seek(frame.time)
            #expect(model.viewport == viewport, "inspecting one small area across frames keeps its place")
        }
        model.jumpFrame(1)
        model.step(0.1)
        #expect(model.viewport == viewport)
    }

    @Test func openingADifferentRecordingStartsAtFit() async throws {
        let (first, folder) = try await editor()
        first.setZoom(5)
        first.detach()
        let url = folder.url.appendingPathComponent("Other.mov")
        try SyntheticMovie.scenes(url, size: CGSize(width: 640, height: 360))
        let other = VideoEditorModel(shot: Shot(url: url))
        #expect(other.viewport == Viewport())
    }

    @Test func zoomingDoesNotMovePinsOrRedactions() async throws {
        let (model, _) = try await editor()
        defer { model.detach() }
        model.dropPin(x: 0.25, y: 0.4)
        model.redact(from: CGPoint(x: 0.5, y: 0.5), to: CGPoint(x: 0.7, y: 0.6))
        let edits = model.edits
        model.setZoom(6, around: CGPoint(x: 100, y: 100))
        model.pan(by: CGPoint(x: 99, y: -99))
        model.zoomActualSize()
        model.zoomToFit()
        #expect(model.edits == edits, "pins and redactions stay in frame fractions")
        #expect(model.exportSize == CGSize(width: 1280, height: 720))
    }

    @Test func windowAnswersTheViewMenuForAVideo() async throws {
        let (model, folder) = try await editor()
        _ = folder
        let controller = VideoEditorWindowController(model: model)
        let window = try #require(controller.window as? FoveoWindow)
        defer { model.detach() }
        let zoomIn = NSMenuItem(title: "Zoom In", action: #selector(ZoomActions.zoomIn(_:)), keyEquivalent: "")
        let fit = NSMenuItem(title: "Zoom to Fit", action: #selector(ZoomActions.zoomToFit(_:)), keyEquivalent: "")
        #expect(window.responds(to: #selector(ZoomActions.zoomIn(_:))))
        #expect(window.validateMenuItem(zoomIn) && !window.validateMenuItem(fit))
        window.zoomIn(nil)
        #expect(model.isZoomed && window.validateMenuItem(fit))
        window.zoomToFit(nil)
        #expect(!model.isZoomed)
    }
}

@MainActor
@Suite struct ViewMenuTests {
    @Test func viewMenuSitsBetweenEditAndTools() {
        Outside.makeInert()
        _ = NSApplication.shared
        MainMenu.install()
        let titles = NSApp.mainMenu?.items.compactMap { $0.submenu?.title } ?? []
        let edit = titles.firstIndex(of: "Edit"), view = titles.firstIndex(of: "View"), tools = titles.firstIndex(of: "Tools")
        #expect(edit != nil && view == (edit ?? -2) + 1 && tools == (view ?? -2) + 1)
    }

    @Test func zoomItemsAndShortcuts() {
        let menu = MainMenu.viewMenu()
        let visible = menu.items.filter { !$0.isHidden }
        #expect(visible.map(\.title) == ["Zoom In", "Zoom Out", "Actual Size", "Zoom to Fit"])
        #expect(visible.map(\.keyEquivalent) == ["+", "-", "", "0"])
        #expect(visible.filter { !$0.keyEquivalent.isEmpty }.allSatisfy { $0.keyEquivalentModifierMask == .command })
        #expect(visible.compactMap(\.action) == [#selector(ZoomActions.zoomIn(_:)), #selector(ZoomActions.zoomOut(_:)),
                                                 #selector(ZoomActions.zoomActualSize(_:)), #selector(ZoomActions.zoomToFit(_:))])
        // ⌘= is the key ⌘+ sits on, so it zooms in too.
        let equals = menu.items.first { $0.keyEquivalent == "=" }
        #expect(equals?.action == #selector(ZoomActions.zoomIn(_:)) && equals?.keyEquivalentModifierMask == .command)
        #expect(equals?.allowsKeyEquivalentWhenHidden == true, "a hidden item only answers its key if it's told to")
    }

    @Test func keyPressesReachTheZoomActions() throws {
        final class Spy: NSObject {
            var calls: [String] = []
            @objc func zoomIn(_ s: Any?) { calls.append("in") }
            @objc func zoomOut(_ s: Any?) { calls.append("out") }
            @objc func zoomToFit(_ s: Any?) { calls.append("fit") }
            @objc func zoomActualSize(_ s: Any?) { calls.append("actual") }
        }
        _ = NSApplication.shared
        let spy = Spy()
        let target = MainMenu.viewMenu()
        let menu = target
        menu.autoenablesItems = false
        for item in menu.items { item.target = spy }
        func press(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags, in menu: NSMenu? = nil) throws -> Bool {
            let made = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                                      windowNumber: 0, context: nil, characters: characters,
                                                      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
            return (menu ?? target).performKeyEquivalent(with: try #require(made))
        }
        #expect(try press("=", 24, .command))
        #expect(try press("+", 24, [.command, .shift]))
        #expect(try press("-", 27, .command))
        #expect(try press("0", 29, .command))
        #expect(spy.calls == ["in", "in", "out", "fit"])
        // ⌘= on its own: only the hidden item can answer it.
        let alone = NSMenu()
        alone.autoenablesItems = false
        let source = MainMenu.viewMenu()
        let hidden = try #require(source.items.first { $0.keyEquivalent == "=" })
        source.removeItem(hidden)
        hidden.target = spy
        alone.addItem(hidden)
        spy.calls = []
        #expect(try press("=", 24, .command, in: alone))
        #expect(spy.calls == ["in"])
    }

    @Test func shortcutsSheetListsZoom() {
        for section in [ShortcutSection.screenshot, .video] {
            let row = section.rows.first { $0.action == "Zoom in, out, fit" }
            #expect(row?.keys == ["⌘+", "⌘-", "⌘0"], "\(section.title) lists zoom")
            #expect(Set(section.rows.map(\.action)).count == section.rows.count)
        }
        // The shortcuts the editors already had are all still there.
        let screenshot = ShortcutSection.screenshot.rows.map(\.action)
        for action in ["Undo, redo", "Copy and close", "Send to agent", "Done", "Deselect, then done", "Back", "Line weight"] {
            #expect(screenshot.contains(action))
        }
        let video = ShortcutSection.video.rows.map(\.action)
        for action in ["Play or pause", "Previous or next keyframe", "Pin", "Redact", "Undo, redo", "Copy keyframes and notes"] {
            #expect(video.contains(action))
        }
    }
}
