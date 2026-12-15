import CoreGraphics

/// How a picture is laid out in its view when it's fitted: how big it is at Fit, how big the view is,
/// and how far it may be zoomed. Zoom and pan are only ever a view transform of this layout.
struct ViewportLayout: Equatable {
    /// Zoom never goes past this multiple of Fit (unless Actual Size needs more).
    static let maxZoom: CGFloat = 8

    /// The picture at Fit, in view points.
    var fitSize: CGSize
    var viewSize: CGSize
    /// Room kept around a picture that's bigger than the view, so its edge can be brought clear of the window edge.
    var margin: CGFloat
    /// The zoom that shows one image pixel per screen pixel (1 when Fit is already that big or bigger).
    var actualZoom: CGFloat

    var maxZoom: CGFloat { max(Self.maxZoom, actualZoom) }
}

/// How far the picture is zoomed in (a multiple of Fit, so 1 is Fit) and where it has been panned to
/// (view points from the centred position). Never touches the picture itself, only how it's shown.
struct Viewport: Equatable {
    /// Zooming out to closer to Fit than this lands on Fit, so a pinch back out never stops just short of it.
    static let fitSnap: CGFloat = 1.02
    /// One ⌘+ or ⌘- press.
    static let step: CGFloat = 1.5
    /// What a two-finger double-tap zooms to, when Actual Size isn't bigger.
    static let smartZoom: CGFloat = 2.5

    var zoom: CGFloat = 1
    var pan: CGPoint = .zero

    var isZoomed: Bool { zoom > 1 }

    /// The most the picture's centre may move from the view's centre on each axis. Nothing when it fits.
    static func panLimit(zoom: CGFloat, in layout: ViewportLayout) -> CGSize {
        func limit(_ content: CGFloat, _ view: CGFloat) -> CGFloat {
            content > view ? (content - view) / 2 + layout.margin : 0
        }
        return CGSize(width: limit(layout.fitSize.width * zoom, layout.viewSize.width),
                      height: limit(layout.fitSize.height * zoom, layout.viewSize.height))
    }

    /// Zoom kept between Fit and the most it may go, with the pan kept where the picture can still be reached.
    func clamped(in layout: ViewportLayout) -> Viewport {
        guard zoom.isFinite, pan.x.isFinite, pan.y.isFinite else { return Viewport() }
        let z = min(max(1, zoom), layout.maxZoom)
        guard z > 1 else { return Viewport() }
        let limit = Self.panLimit(zoom: z, in: layout)
        return Viewport(zoom: z, pan: CGPoint(x: min(max(-limit.width, pan.x), limit.width),
                                              y: min(max(-limit.height, pan.y), limit.height)))
    }

    /// Zooms to `target`, keeping whatever is under `anchor` (a view point) where it is.
    /// `snapsToFit` lets a zoom-out that ends just short of Fit land on it; Actual Size asks for its exact zoom instead.
    func zoomed(to target: CGFloat, around anchor: CGPoint, snapsToFit: Bool = true, in layout: ViewportLayout) -> Viewport {
        let from = clamped(in: layout)
        var to = min(max(1, target), layout.maxZoom)
        if snapsToFit, to < from.zoom, to <= Self.fitSnap { to = 1 }
        let centre = CGPoint(x: layout.viewSize.width / 2, y: layout.viewSize.height / 2)
        let ratio = to / from.zoom
        // The anchor sits at (anchor - centre) from the picture's centre minus the pan; scaling keeps that spot fixed.
        let moved = Viewport(zoom: to, pan: CGPoint(
            x: (anchor.x - centre.x) - (anchor.x - centre.x - from.pan.x) * ratio,
            y: (anchor.y - centre.y) - (anchor.y - centre.y - from.pan.y) * ratio
        ))
        return moved.clamped(in: layout)
    }

    func panned(by delta: CGPoint, in layout: ViewportLayout) -> Viewport {
        let from = clamped(in: layout)
        return Viewport(zoom: from.zoom, pan: CGPoint(x: from.pan.x + delta.x, y: from.pan.y + delta.y)).clamped(in: layout)
    }
}

/// Where the image sits in the editor canvas: the image (plus any beautify padding) is fitted
/// and centred in the view, never shown bigger than its real size on screen, then zoomed and panned.
struct CanvasGeometry {
    /// Room left around the image so it doesn't touch the window edges.
    static let inset: CGFloat = 28

    /// The screenshot in pixels.
    var imageSize: CGSize
    /// Beautify padding around the image, in image pixels.
    var pad: CGFloat
    /// The canvas view's size in points.
    var viewSize: CGSize
    /// Pixels per point of the screenshot, so a Retina capture shows at its real size at most.
    var pixelScale: CGFloat
    /// How far in, as a multiple of Fit. 1 is Fit.
    var zoom: CGFloat = 1
    /// Where the zoomed picture has been dragged to, in view points from centred.
    var pan: CGPoint = .zero

    /// The image plus padding, in image pixels.
    var contentSize: CGSize {
        CGSize(width: imageSize.width + pad * 2, height: imageSize.height + pad * 2)
    }

    /// View points per image pixel at Fit.
    var fitScale: CGFloat {
        let availWidth = viewSize.width - CanvasGeometry.inset * 2
        let availHeight = viewSize.height - CanvasGeometry.inset * 2
        guard contentSize.width > 0, contentSize.height > 0 else { return 1 }
        return max(0.01, min(availWidth / contentSize.width, availHeight / contentSize.height, 1 / pixelScale))
    }

    /// What the viewport maths needs to know about this picture and view.
    var layout: ViewportLayout {
        ViewportLayout(
            fitSize: CGSize(width: contentSize.width * fitScale, height: contentSize.height * fitScale),
            viewSize: viewSize, margin: CanvasGeometry.inset, actualZoom: max(1, 1 / (fitScale * pixelScale))
        )
    }

    /// The zoom and pan actually in force: always inside what the view can show.
    var viewport: Viewport { Viewport(zoom: zoom, pan: pan).clamped(in: layout) }

    /// View points per image pixel.
    var scale: CGFloat { fitScale * viewport.zoom }

    /// Top-left of the padded content, in view points.
    var contentOrigin: CGPoint {
        let pan = viewport.pan
        return CGPoint(x: (viewSize.width - contentSize.width * scale) / 2 + pan.x,
                       y: (viewSize.height - contentSize.height * scale) / 2 + pan.y)
    }

    /// Top-left of the image itself, in view points.
    var imageOrigin: CGPoint {
        CGPoint(x: contentOrigin.x + pad * scale, y: contentOrigin.y + pad * scale)
    }

    func toImage(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - imageOrigin.x) / scale, y: (p.y - imageOrigin.y) / scale)
    }

    func toView(_ p: CGPoint) -> CGPoint {
        CGPoint(x: imageOrigin.x + p.x * scale, y: imageOrigin.y + p.y * scale)
    }

    func toView(_ r: CGRect) -> CGRect {
        CGRect(origin: toView(r.origin), size: CGSize(width: r.width * scale, height: r.height * scale))
    }
}
