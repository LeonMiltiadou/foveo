import AppKit
import SwiftUI

/// Zoom and pan for an editor's picture, shared by the screenshot and video editors so the menu, keys,
/// trackpad and the status-line control all do exactly the same thing. Zooming is only ever a view
/// transform: it never changes the image, the pins' coordinates or what gets exported.
@MainActor
protocol ViewportZooming: AnyObject {
    /// What the editor last asked for. Read it through `zoomLevel`, which is always inside what the view can show.
    var viewport: Viewport { get set }
    /// How the picture sits in its view at Fit.
    var viewportLayout: ViewportLayout { get }
    /// What Fit reads as on screen, as a percentage of the picture's real size.
    var fitPercent: CGFloat { get }
    /// Tells whatever shows the zoom (the status-line control) to look again, when only the view's size changed.
    func viewportMetricsChanged()
}

extension ViewportZooming {
    private var current: Viewport { viewport.clamped(in: viewportLayout) }
    private var centre: CGPoint {
        let size = viewportLayout.viewSize
        return CGPoint(x: size.width / 2, y: size.height / 2)
    }

    /// How far in, as a multiple of Fit.
    var zoomLevel: CGFloat { current.zoom }
    var isZoomed: Bool { current.isZoomed }
    var canZoomIn: Bool { zoomLevel < viewportLayout.maxZoom - 0.001 }
    var canZoomOut: Bool { isZoomed }
    var canZoomToFit: Bool { isZoomed }
    /// False when the picture is already at its real size, or can't be shown that big.
    var canZoomActualSize: Bool {
        abs(zoomLevel - viewportLayout.actualZoom) > 0.001
    }

    /// "Fit", or "250%" of the picture's real size.
    var zoomLabel: String {
        isZoomed ? "\(Int((fitPercent * zoomLevel).rounded()))%" : "Fit"
    }

    func zoomIn() { setZoom(zoomLevel * Viewport.step) }
    func zoomOut() { setZoom(zoomLevel / Viewport.step) }
    func zoomToFit() { viewport = Viewport() }
    func zoomActualSize() { setZoom(viewportLayout.actualZoom, snapsToFit: false) }

    /// Zooms to a multiple of Fit around a view point (the middle of the view when none).
    func setZoom(_ zoom: CGFloat, around anchor: CGPoint? = nil, snapsToFit: Bool = true) {
        viewport = viewport.zoomed(to: zoom, around: anchor ?? centre, snapsToFit: snapsToFit, in: viewportLayout)
    }

    /// Multiplies the zoom by `factor` around a view point, as a pinch does.
    func zoom(by factor: CGFloat, around anchor: CGPoint? = nil) {
        guard factor.isFinite, factor > 0 else { return }
        setZoom(zoomLevel * factor, around: anchor)
    }

    func pan(by delta: CGPoint) {
        guard isZoomed else { return }
        viewport = viewport.panned(by: delta, in: viewportLayout)
    }

    /// Brings zoom and pan back inside what the view can show, after it changed size or the picture changed.
    func reclampViewport() {
        let fixed = current
        if fixed != viewport { viewport = fixed } else { viewportMetricsChanged() }
    }

    /// A two-finger double-tap: back to Fit when zoomed in, otherwise in to the real size (or a good close look).
    func toggleSmartZoom(around anchor: CGPoint) {
        if isZoomed {
            zoomToFit()
        } else {
            setZoom(max(viewportLayout.actualZoom, Viewport.smartZoom), around: anchor)
        }
    }

    // MARK: Trackpad and mouse

    func handleMagnify(_ event: NSEvent, at point: CGPoint) {
        zoom(by: 1 + event.magnification, around: point)
    }

    /// Two-finger scroll pans a zoomed picture, and ⌘-scroll zooms (for a mouse wheel). False when the event
    /// isn't ours: at Fit a plain scroll has nothing to move, so it's left alone.
    @discardableResult
    func handleScroll(_ event: NSEvent, at point: CGPoint) -> Bool {
        let precise = event.hasPreciseScrollingDeltas
        if event.modifierFlags.contains(.command) {
            if event.scrollingDeltaY != 0 { zoom(by: exp(event.scrollingDeltaY * (precise ? 0.01 : 0.08)), around: point) }
            return true
        }
        guard isZoomed else { return false }
        let k: CGFloat = precise ? 1 : 10
        pan(by: CGPoint(x: event.scrollingDeltaX * k, y: event.scrollingDeltaY * k))
        return true
    }
}

/// The small `−  Fit  +` control in an editor's status line.
struct ZoomControl<Model: ViewportZooming & ObservableObject>: View {
    @ObservedObject var model: Model
    /// Runs after a click, e.g. to hand the keyboard back to the canvas.
    var after: () -> Void = {}

    var body: some View {
        HStack(spacing: 0) {
            step("minus", help: "Zoom out (⌘-)", enabled: model.canZoomOut) { model.zoomOut() }
            Button { model.zoomToFit(); after() } label: {
                Text(model.zoomLabel)
                    .font(MacChrome.mono).foregroundStyle(FoveoTheme.secondary)
                    .frame(minWidth: 44, minHeight: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(model.isZoomed ? "Zoom to fit (⌘0)" : "Showing the whole picture. Pinch or ⌘+ to zoom in.")
            .accessibilityLabel("Zoom")
            .accessibilityValue(model.zoomLabel)
            step("plus", help: "Zoom in (⌘+)", enabled: model.canZoomIn) { model.zoomIn() }
        }
        .fixedSize()
    }

    private func step(_ symbol: String, help: String, enabled: Bool, _ action: @escaping () -> Void) -> some View {
        Button { action(); after() } label: {
            Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(FoveoTheme.secondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled).opacity(enabled ? 1 : 0.35)
        .help(help).accessibilityLabel(help)
    }
}

/// Brings the trackpad's pinch, two-finger scroll and two-finger double-tap to a SwiftUI picture, which
/// has none of its own. It sits behind the picture and listens for events over its own area without
/// ever taking a click, so drawing and selecting work as before.
struct ViewportEvents<Model: ViewportZooming>: NSViewRepresentable {
    let model: Model

    func makeNSView(context: Context) -> EventView { EventView() }

    func updateNSView(_ view: EventView, context: Context) {
        view.magnify = { [weak model] event, point in model?.handleMagnify(event, at: point) }
        view.scroll = { [weak model] event, point in model?.handleScroll(event, at: point) ?? false }
        view.smartMagnify = { [weak model] point in model?.toggleSmartZoom(around: point) }
    }

    static func dismantleNSView(_ view: EventView, coordinator: ()) { view.stop() }

    final class EventView: NSView {
        var magnify: (NSEvent, CGPoint) -> Void = { _, _ in }
        var scroll: (NSEvent, CGPoint) -> Bool = { _, _ in false }
        var smartMagnify: (CGPoint) -> Void = { _ in }
        private var monitor: Any?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.magnify, .smartMagnify, .scrollWheel]) { [weak self] event in
                guard let self else { return event }
                return self.route(event)
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

        /// Our events are the ones that happen over this view, in this window. Everything else carries on.
        private func route(_ event: NSEvent) -> NSEvent? {
            guard event.window === window, window != nil else { return event }
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point) else { return event }
            switch event.type {
            case .magnify:
                magnify(event, point)
                return nil
            case .smartMagnify:
                smartMagnify(point)
                return nil
            default:
                return scroll(event, point) ? nil : event
            }
        }
    }
}
