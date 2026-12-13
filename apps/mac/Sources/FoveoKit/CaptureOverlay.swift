import AppKit

/// Foveo's own capture: freezes every screen first, so menus and hover states
/// stay put while you pick an area or a window. Includes a pixel loupe and live coordinates.
/// This part runs the overlays and sends what you picked to the saver.
@MainActor
final class CaptureController {
    static let shared = CaptureController()

    enum Mode: String { case area, window }

    /// Always omit the stack. Captures started inside Studio also omit Studio itself.
    var excludedWindowNumbers: () -> [Int] = { [] }

    private var overlays: [CaptureOverlayWindow] = []
    private var previousApp: NSRunningApplication?
    private var isCapturing = false
    // MARK: Entry points

    private(set) var pinOnCapture = false

    func setPin(_ pin: Bool) {
        pinOnCapture = pin
        for case let view as CaptureOverlayView in overlays.compactMap(\.contentView) {
            view.refreshHUD()
        }
    }

    func capture(_ key: HotKeys.Key, excluding studio: Int? = nil) {
        switch key {
        case .pin: start(.area, pin: true, excluding: studio)
        case .four: start(.area, excluding: studio)
        case .eight: start(.window, excluding: studio)
        case .nine: captureFullScreen(excluding: studio)
        }
    }

    func start(_ mode: Mode, pin: Bool = false, excluding studio: Int? = nil) {
        guard !isCapturing else {
            Log.capture.debug("start.ignored reason=already-capturing")
            return
        }
        guard Outside.allows("capture"), ScreenCapturePermission.ensure() else { return }
        isCapturing = true
        Log.capture.info("start mode=\(mode.rawValue, privacy: .public)")
        ActivityLog.record(.captureStart, ["mode": mode.rawValue])
        pinOnCapture = pin
        startedAt = Date()
        rememberFrontApp()
        Task {
            do {
                let frozen = try await ScreenGrabber.freezeScreens(excluding: excludedWindowNumbers() + [studio].compactMap { $0 })
                let windows = ScreenGrabber.pickableWindows().filter { Int($0.id) != studio }
                showOverlays(frozen: frozen, windows: windows, mode: mode)
            } catch {
                finish()
                report(error)
            }
        }
    }

    func captureFullScreen(excluding studio: Int? = nil) {
        guard !isCapturing else {
            Log.capture.debug("start.ignored reason=already-capturing")
            return
        }
        guard Outside.allows("capture"), ScreenCapturePermission.ensure() else { return }
        isCapturing = true
        let screen = NSScreen.underMouse
        Log.capture.info("start mode=fullscreen screen=\(screen.displayID ?? 0)")
        ActivityLog.record(.captureStart, ["mode": "fullscreen"])
        Task {
            defer { isCapturing = false }
            do {
                guard let shot = try await ScreenGrabber.freezeScreens(excluding: excludedWindowNumbers() + [studio].compactMap { $0 })
                    .first(where: { $0.screen == screen }) else {
                    Log.capture.error("fullscreen.no-screen screen=\(screen.displayID ?? 0)")
                    return
                }
                ActivityLog.record(.captureDone, ["mode": "fullscreen", "ms": 0])
                ScreenshotSaver.save(shot.image, pixelScale: screen.backingScaleFactor)
            } catch {
                report(error)
            }
        }
    }

    private func report(_ error: Error) {
        Log.capture.error("failed error=\(error.localizedDescription, privacy: .public)")
        NSSound.beep()
    }

    // MARK: Overlay

    private func showOverlays(frozen: [FrozenScreen], windows: [PickableWindow], mode: Mode) {
        guard Outside.allows("capture-overlay") else { finish(); return }
        NSApp.activate()
        let mouse = NSScreen.underMouse
        for f in frozen {
            let window = CaptureOverlayWindow(screen: f.screen)
            let view = CaptureOverlayView(frozen: f, windows: windows, mode: mode, controller: self)
            window.contentView = view
            window.setFrame(f.screen.frame, display: false)
            overlays.append(window)
            if f.screen == mouse {
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(view)
            } else {
                window.orderFrontRegardless()
            }
        }
        overlays.forEach { $0.contentView?.needsDisplay = true }
        NSCursor.crosshair.set()
        Log.capture.debug("overlay.shown screens=\(frozen.count) windows=\(windows.count)")
    }

    /// Keeps every overlay in the same mode when Space toggles it.
    func setMode(_ mode: Mode) {
        Log.capture.debug("mode.changed mode=\(mode.rawValue, privacy: .public)")
        for case let view as CaptureOverlayView in overlays.compactMap(\.contentView) {
            view.mode = mode
        }
    }

    /// When the current capture began, to note how long choosing took.
    private var startedAt: Date?

    private func noteChosen(_ mode: String) {
        let ms = startedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
        ActivityLog.record(.captureDone, ["mode": mode, "ms": ms])
    }

    func cancel() {
        Log.capture.info("cancel")
        ActivityLog.record(.captureCancel, ["ms": startedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0])
        finish()
    }

    func finishArea(_ frozen: FrozenScreen, pixelRect: CGRect) {
        finish()
        Log.capture.info("area.chosen size=\(Int(pixelRect.width))x\(Int(pixelRect.height)) screen=\(frozen.screen.displayID ?? 0)")
        noteChosen("area")
        guard let crop = frozen.image.cropping(to: pixelRect.integral) else {
            Log.capture.error("area.crop-failed")
            return
        }
        ScreenshotSaver.save(crop, pixelScale: frozen.screen.backingScaleFactor, pin: pinOnCapture)
    }

    func finishWindow(_ window: PickableWindow, frozen: FrozenScreen, pixelRect: CGRect, withShadow: Bool) {
        finish()
        Log.capture.info("window.chosen app=\(window.app, privacy: .public) size=\(Int(pixelRect.width))x\(Int(pixelRect.height)) shadow=\(withShadow)")
        noteChosen("window")
        let pin = pinOnCapture
        let scale = frozen.screen.backingScaleFactor
        Task {
            var image: CGImage
            do {
                image = try await ScreenGrabber.captureWindow(window, scale: scale)
            } catch {
                // Still worth saving what was on screen, even with something covering the window.
                Log.capture.notice("window.fallback reason=frozen-crop error=\(error.localizedDescription, privacy: .public)")
                guard let crop = frozen.image.cropping(to: pixelRect.integral) else {
                    Log.capture.error("window.crop-failed")
                    return
                }
                image = crop
            }
            if withShadow {
                if let shadowed = ImageEffects.addWindowShadow(image, scale: scale) {
                    image = shadowed
                } else {
                    Log.capture.error("window.shadow-failed")
                }
            }
            ScreenshotSaver.save(image, pixelScale: scale, source: CaptureSource(app: window.app, window: window.title), pin: pin)
        }
    }

    private func finish() {
        overlays.forEach { $0.orderOut(nil) }
        overlays.removeAll()
        isCapturing = false
        if let app = previousApp, app != NSRunningApplication.current {
            app.activate()
        }
        previousApp = nil
    }

    private func rememberFrontApp() {
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front == NSRunningApplication.current ? nil : front
    }
}
