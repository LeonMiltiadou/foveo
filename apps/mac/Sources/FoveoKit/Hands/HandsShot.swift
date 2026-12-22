import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// The picture `hands_look` returns with `image`: the bound window as it shows on screen, with the app's own
/// palettes over it and nothing of any other app or of Foveo (its pill and brackets are other windows, so they
/// are never in it). Password fields are blacked out before encoding. Sized for a model to read.
enum HandsShot {
    /// The long side, in pixels: enough to read a toolbar, small enough for any model.
    static let maxSide: CGFloat = 1568
    /// The schema's limit on the data URL.
    static let maxLength = 900_000

    enum Failure: Error, Equatable {
        case webContent, screenRecording, notOnScreen, cropGone, menuUnavailable, unchecked, mostlyOffDisplay, failed

        /// The line the look's outline ends with instead of a picture: what happened, and what to do.
        var note: String {
            switch self {
            case .webContent:
                "(No image: macOS cannot verify every password field in web content. Use the outline or a connected browser tab.)"
            case .screenRecording:
                "(No image: Screen Recording is off for Foveo. Ask the person to turn on Foveo in System Settings > Privacy & Security > Screen & System Audio Recording, then look again. The outline above still works without it.)"
            case .notOnScreen: "(No image: the window is not on screen. Bring it forward, or look again.)"
            case .cropGone: "(No image: that ref is no longer in the window. Look again for a fresh ref.)"
            case .menuUnavailable: "(No image: the open menu could not be matched safely. Use a fresh outline for menu items.)"
            case .unchecked: "(No image: Foveo could not read every part of the window in time to black out password fields, so it took no picture. Look again, or use the outline.)"
            case .mostlyOffDisplay: "(No image: less than half of the window, or none of that crop, is on its display (mostly_off_display). Ask the person to move it onto the screen, then look again.)"
            case .failed: "(No image: the capture failed. Look again.)"
            }
        }
    }

    /// What a look asked for: nothing, the whole window, or a crop around one ref.
    enum Request: Equatable {
        case window
        case crop(String)

        /// `image` as the schema takes it: false or "none" (nothing), true or "window", or {crop: ref}.
        init?(_ value: Any?) {
            if let flag = value as? Bool { if flag { self = .window } else { return nil } }
            else if let text = value as? String { if text == "window" { self = .window } else { return nil } }
            else if let ref = (value as? JSONObject)?["crop"] as? String { self = .crop(ref) }
            else { return nil }
        }
    }

    /// The app's pop-up menu windows (context menus, pop-up button menus) on screen over the area: shown in the
    /// picture as they show on screen. Only that app's, only at the pop-up menu level, and only the windows of
    /// `menus`, the menus that opened over the bound window (global frames): another document's menu never.
    static func menuWindows(_ rows: [[String: Any]], pid: pid_t, area: CGRect, menus: [CGRect]) -> Set<CGWindowID> {
        let level = Int(CGWindowLevelForKey(.popUpMenuWindow))
        return Set(rows.compactMap { row -> CGWindowID? in
            guard (row[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid, row[kCGWindowLayer as String] as? Int == level,
                  (row[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let id = row[kCGWindowNumber as String] as? Int,
                  let bounds = (row[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  bounds.intersects(area),
                  menus.contains(where: { bounds.insetBy(dx: -12, dy: -12).contains($0) && $0.insetBy(dx: -12, dy: -12).contains(bounds) }) else { return nil }
            return CGWindowID(id)
        })
    }

    /// A picture and how it maps onto the window.
    struct Shot {
        let url: String
        let map: ImageMap
        let pixels: CGSize
        let window: CGSize
        var masking = "verified"
        var hints = [JSONObject]()

        /// image_meta as the schema gives it.
        var meta: JSONObject {
            let rect = map.visible
            return [
                "window_points": ["w": Double(window.width), "h": Double(window.height)],
                "image_pixels": ["w": Double(pixels.width), "h": Double(pixels.height)],
                "scale": (Double(map.scale) * 1000).rounded() / 1000,
                "clipped": map.clipped,
                "visible_rect": ["x": Double(rect.minX), "y": Double(rect.minY), "width": Double(rect.width), "height": Double(rect.height)],
                "masking": masking,
            ]
        }
    }

    /// How a look or proof picture maps onto its window: the part of the window it shows (points from the window's
    /// top-left) and image pixels per point. Kept per window for `space: "image"`.
    struct ImageMap: Equatable {
        let generation: Int
        let visible: CGRect
        /// The picture's size in pixels: each axis maps on its own.
        let pixels: CGSize
        let clipped: Bool

        /// Image pixels per window point across.
        var scale: CGFloat { visible.width > 0 ? pixels.width / visible.width : 0 }

        /// A pixel of the picture as points from the window's top-left, or nil when it is outside the picture.
        func point(_ x: Double, _ y: Double) -> CGPoint? {
            guard pixels.width > 0, pixels.height > 0, x.isFinite, y.isFinite, x >= 0, y >= 0,
                  x <= Double(pixels.width), y <= Double(pixels.height) else { return nil }
            return CGPoint(x: visible.minX + CGFloat(x) * visible.width / pixels.width,
                           y: visible.minY + CGFloat(y) * visible.height / pixels.height)
        }
    }

    /// The display a window is on: the one holding most of it.
    static func mainDisplay(of frame: CGRect, among displays: [CGRect]) -> CGRect? {
        displays.max { overlap(frame, $0) < overlap(frame, $1) }.flatMap { overlap(frame, $0) > 0 ? $0 : nil }
    }

    static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let both = a.intersection(b)
        return both.isNull ? 0 : both.width * both.height
    }

    /// The part of `area` to capture: what of it is on the window's main display. Nil when less than half of the
    /// window is there, or none of the area: a picture of a sliver would mislead more than help.
    static func visible(area: CGRect, window: CGRect, display: CGRect) -> CGRect? {
        guard window.width > 0, window.height > 0, overlap(window, display) * 2 >= window.width * window.height else { return nil }
        let shown = area.intersection(display)
        return shown.isNull || shown.width < 1 || shown.height < 1 ? nil : shown
    }

    /// The area to capture in global points (top-left origin): the window, or a crop around a control with a
    /// margin, kept inside the window.
    static func area(window: CGRect, crop: CGRect?) -> CGRect? {
        guard let crop else { return window }
        let padded = crop.insetBy(dx: -24, dy: -24).intersection(window)
        return padded.isNull || padded.width < 1 || padded.height < 1 ? nil : padded
    }

    /// Pixels per point for the picture: the display's own, shrunk so the long side fits `maxSide`.
    static func scale(area: CGSize, display: CGFloat) -> CGFloat {
        let long = max(area.width, area.height)
        guard long > 0 else { return display }
        return min(display, maxSide / long)
    }

    /// A mask (global points) in the picture's pixels, bottom-left origin as Core Graphics draws. Each axis has
    /// its own scale: a narrow picture rounds its width further from exact than its height.
    static func pixels(_ mask: CGRect, area: CGRect, scale: CGSize, height: Int) -> CGRect {
        let padded = mask.insetBy(dx: -2, dy: -2)
        return CGRect(x: (padded.minX - area.minX) * scale.width, y: CGFloat(height) - (padded.maxY - area.minY) * scale.height,
                      width: padded.width * scale.width, height: padded.height * scale.height)
    }

    /// Blacks out every mask and encodes a JPEG data URL under the schema's limit, shrinking if it must. Returns
    /// the URL and the final picture's size in pixels.
    static func encode(_ image: CGImage, masks: [CGRect]) -> (String, CGSize)? {
        guard let frame = masked(image, masks: masks) else { return nil }
        return jpeg(frame.image)
    }

    struct MaskedFrame {
        let image: CGImage
        let exclusions: [CGRect] // top-left pixel coordinates
        fileprivate init(image: CGImage, exclusions: [CGRect]) {
            self.image = image
            self.exclusions = exclusions
        }

        // Derive the crop from redacted pixels only. Map the integral pixel
        // edges back into points so hit testing agrees at fractional scales.
        func crop(to area: CGRect, in captured: CGRect) -> (MaskedFrame, CGRect)? {
            if area.contains(captured) { return (self, captured) }
            let shown = area.intersection(captured)
            guard !shown.isNull, shown.width >= 1, shown.height >= 1 else { return nil }
            let sx = CGFloat(image.width) / captured.width, sy = CGFloat(image.height) / captured.height
            let pixels = CGRect(x: (shown.minX - captured.minX) * sx, y: (shown.minY - captured.minY) * sy,
                                width: shown.width * sx, height: shown.height * sy).integral
                .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard !pixels.isEmpty, let cropped = image.cropping(to: pixels) else { return nil }
            let masks = exclusions.map { $0.offsetBy(dx: -pixels.minX, dy: -pixels.minY) }
            let points = CGRect(x: captured.minX + pixels.minX / sx, y: captured.minY + pixels.minY / sy,
                                width: pixels.width / sx, height: pixels.height / sy)
            return (MaskedFrame(image: cropped, exclusions: masks), points)
        }
    }

    static func masked(_ image: CGImage, masks: [CGRect]) -> MaskedFrame? {
        let width = image.width, height = image.height
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        for mask in masks { context.fill(mask) }
        guard let masked = context.makeImage() else { return nil }
        return MaskedFrame(image: masked, exclusions: masks.map {
            CGRect(x: $0.minX, y: CGFloat(height) - $0.maxY, width: $0.width, height: $0.height)
        })
    }

    private static func jpeg(_ masked: CGImage) -> (String, CGSize)? {
        for (quality, shrink) in [(0.72, 1.0), (0.55, 0.75), (0.45, 0.5), (0.4, 0.35)] {
            guard let scaled = shrink == 1 ? masked : resized(masked, by: shrink) else { continue }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { continue }
            let url = "data:image/jpeg;base64," + (data as Data).base64EncodedString()
            if url.count <= maxLength { return (url, CGSize(width: scaled.width, height: scaled.height)) }
        }
        return nil
    }

    private static func resized(_ image: CGImage, by factor: Double) -> CGImage? {
        let width = max(1, Int(Double(image.width) * factor)), height = max(1, Int(Double(image.height) * factor))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// Captures `area` (global points) of the display the window is on, with only `windows` (the window and the
    /// palettes whose password fields were read) in the picture, then masks and encodes it. Only the part on the
    /// window's main display is captured (clipped). Blocks the calling thread (never the main thread) until done.
    static func capture(window: CGWindowID, frame: CGRect, generation: Int, pid: pid_t, windows: Set<CGWindowID>, area: CGRect,
                        masks: [CGRect], masking: String = "verified", visual: HandsVision.Request? = nil, valid: () -> Bool = { true }, stillCovered: () -> Bool) -> Result<Shot, Failure> {
        guard CGPreflightScreenCaptureAccess() else { return .failure(.screenRecording) }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            box.result = await grab(window: window, frame: frame, pid: pid, windows: windows)
            done.signal()
        }
        guard done.wait(timeout: .now() + 5) == .success, let result = box.result else { return .failure(.failed) }
        switch result {
        case .failure(let failure): return .failure(failure)
        case .success(let (image, captured, windowFrame)):
            guard windowFrame == frame, stillCovered() else { return .failure(.unchecked) }
            let scale = CGSize(width: CGFloat(image.width) / captured.width, height: CGFloat(image.height) / captured.height)
            let pixelMasks = masks.map { pixels($0, area: captured, scale: scale, height: image.height) }
            guard valid(), let redacted = masked(image, masks: pixelMasks) else { return .failure(.unchecked) }
            guard let (masked, shown) = redacted.crop(to: area, in: captured) else { return .failure(.cropGone) }
            let rendered = visual.map { HandsVision.render($0, frame: masked, area: shown, valid: valid) }
            guard let (url, size) = jpeg(rendered?.0 ?? masked.image) else { return .failure(.failed) }
            if visual != nil, !valid() || !stillCovered() { return .failure(.unchecked) }
            // Relative to the window where the capture saw it (it may have moved since the area was read).
            let visible = shown.offsetBy(dx: -windowFrame.minX, dy: -windowFrame.minY)
            let map = ImageMap(generation: generation, visible: visible, pixels: size,
                               clipped: !shown.insetBy(dx: -1, dy: -1).contains(area))
            return .success(Shot(url: url, map: map, pixels: size, window: windowFrame.size, masking: masking, hints: rendered?.1 ?? []))
        }
    }

    /// Lightweight cropped capture of `region` (global points) from a single bound window for pixel-diff
    /// verification when Screen Recording is granted. Skips any crop intersecting a password mask and
    /// never persists or returns pixel data.
    static func captureRegion(window: CGWindowID, frame: CGRect, pid: pid_t, region: CGRect, masks: [CGRect] = []) -> CGImage? {
        guard !Thread.isMainThread, CGPreflightScreenCaptureAccess() else { return nil }
        let target = region.intersection(frame)
        guard !target.isNull, target.width >= 2, target.height >= 2 else { return nil }
        if masks.contains(where: { $0.insetBy(dx: -2, dy: -2).intersects(target) }) { return nil }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            box.result = await grab(window: window, frame: frame, pid: pid, windows: [window])
            done.signal()
        }
        guard done.wait(timeout: .now() + 1.5) == .success,
              case .success(let (image, captured, windowFrame)) = box.result,
              windowFrame == frame else { return nil }
        let shown = target.intersection(captured)
        guard !shown.isNull, shown.width >= 1, shown.height >= 1 else { return nil }
        let sx = CGFloat(image.width) / max(1, captured.width)
        let sy = CGFloat(image.height) / max(1, captured.height)
        let pixels = CGRect(x: (shown.minX - captured.minX) * sx, y: (shown.minY - captured.minY) * sy,
                            width: shown.width * sx, height: shown.height * sy).integral
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !pixels.isEmpty else { return nil }
        return image.cropping(to: pixels)
    }

    /// True when two downscaled grayscale luma buffers (`<= maxDimension` px per axis) differ by at least
    /// `minChangedPixels` pixels with luma delta `>= deltaThreshold`. Ignores single-pixel noise.
    static func lumaPixelsDiffer(
        _ before: CGImage,
        _ after: CGImage,
        deltaThreshold: Int = 14,
        minChangedPixels: Int = 6,
        maxDimension: Int = 128
    ) -> Bool {
        let width = min(before.width, after.width)
        let height = min(before.height, after.height)
        guard width > 0, height > 0 else { return false }
        let scale = min(1.0, Double(maxDimension) / Double(max(width, height)))
        let sampleW = max(1, Int((Double(width) * scale).rounded()))
        let sampleH = max(1, Int((Double(height) * scale).rounded()))
        var bufA = [UInt8](repeating: 0, count: sampleW * sampleH)
        var bufB = [UInt8](repeating: 0, count: sampleW * sampleH)
        let space = CGColorSpaceCreateDeviceGray()
        let rect = CGRect(x: 0, y: 0, width: sampleW, height: sampleH)
        let drewA = bufA.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(data: ptr.baseAddress, width: sampleW, height: sampleH, bitsPerComponent: 8,
                                      bytesPerRow: sampleW, space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(before, in: rect)
            return true
        }
        let drewB = bufB.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(data: ptr.baseAddress, width: sampleW, height: sampleH, bitsPerComponent: 8,
                                      bytesPerRow: sampleW, space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(after, in: rect)
            return true
        }
        guard drewA, drewB else { return false }
        var changed = 0
        for i in 0..<(sampleW * sampleH) {
            if abs(Int(bufA[i]) - Int(bufB[i])) >= deltaThreshold {
                changed += 1
                if changed >= minChangedPixels { return true }
            }
        }
        return false
    }

    /// True when two canvas snapshots differ visibly (at least `minChangedPixels` pixels whose RGB channels
    /// shifted by at least `threshold`), ignoring single-pixel compression/cursor noise.
    static func pixelsDiffer(_ before: CGImage, _ after: CGImage, threshold: Int = 12, minChangedPixels: Int = 3) -> Bool {
        let width = min(before.width, after.width)
        let height = min(before.height, after.height)
        guard width > 0, height > 0 else { return false }
        let sampleW = min(width, 256)
        let sampleH = min(height, 256)
        let bytesPerRow = sampleW * 4
        var bufA = [UInt8](repeating: 0, count: bytesPerRow * sampleH)
        var bufB = [UInt8](repeating: 0, count: bytesPerRow * sampleH)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.noneSkipLast.rawValue
        let rect = CGRect(x: 0, y: 0, width: sampleW, height: sampleH)
        let drewA = bufA.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(data: ptr.baseAddress, width: sampleW, height: sampleH, bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow, space: space, bitmapInfo: info) else { return false }
            ctx.draw(before, in: rect)
            return true
        }
        let drewB = bufB.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(data: ptr.baseAddress, width: sampleW, height: sampleH, bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow, space: space, bitmapInfo: info) else { return false }
            ctx.draw(after, in: rect)
            return true
        }
        guard drewA, drewB else { return false }
        var changed = 0
        let count = sampleW * sampleH
        for i in 0..<count {
            let offset = i * 4
            let dr = abs(Int(bufA[offset]) - Int(bufB[offset]))
            let dg = abs(Int(bufA[offset + 1]) - Int(bufB[offset + 1]))
            let db = abs(Int(bufA[offset + 2]) - Int(bufB[offset + 2]))
            if max(dr, max(dg, db)) >= threshold {
                changed += 1
                if changed >= minChangedPixels { return true }
            }
        }
        return false
    }

    private final class Box: @unchecked Sendable { var result: Result<(CGImage, CGRect, CGRect), Failure>? }

    /// Removes any Foveo overlay window IDs (pill, brackets, halo, trail) from a capture window set.
    static func excludingOverlayWindows(_ windows: Set<CGWindowID>, excluded: Set<CGWindowID>) -> Set<CGWindowID> {
        windows.subtracting(excluded)
    }

    /// Capture path chosen for a screenshot: single-window captures use `desktopIndependentWindow`
    /// so partly off-screen windows are captured in full (`clipped: false`); multi-window captures
    /// (with separate floating palettes or menus) fall back to display-scoped compositing.
    enum CaptureMode: Equatable {
        case desktopIndependentWindow(captured: CGRect)
        case displayComposite(shown: CGRect)
    }

    static func captureMode(windowCount: Int, windowFrame: CGRect, display: CGRect?) -> Result<CaptureMode, Failure> {
        if windowCount == 1 {
            guard windowFrame.width >= 1, windowFrame.height >= 1 else { return .failure(.notOnScreen) }
            return .success(.desktopIndependentWindow(captured: windowFrame))
        }
        guard let display else { return .failure(.notOnScreen) }
        guard let shown = visible(area: windowFrame, window: windowFrame, display: display) else {
            return .failure(.mostlyOffDisplay)
        }
        return .success(.displayComposite(shown: shown))
    }

    /// The picture, the part of `area` it shows, and the window's frame as the capture saw it.
    private static func grab(window: CGWindowID, frame: CGRect, pid: pid_t, windows wanted: Set<CGWindowID>) async -> Result<(CGImage, CGRect, CGRect), Failure> {
        do {
            let overlays = HandsHUD.activeOverlayWindowIDs()
            let cleanWanted = excludingOverlayWindows(wanted, excluded: overlays)
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let target = content.windows.first(where: { $0.windowID == window }) else { return .failure(.notOnScreen) }
            // The window and its checked palettes; never another window, another app, or Foveo's own overlays (pill, halo, brackets, trails).
            let windows = content.windows.filter {
                cleanWanted.contains($0.windowID) && !overlays.contains($0.windowID)
                    && $0.owningApplication?.processID == pid && $0.isOnScreen
            }
            guard target.frame == frame, cleanWanted.contains(window), Set(windows.map(\.windowID)) == cleanWanted else { return .failure(.failed) }
            let image: CGImage
            let shown: CGRect
            if cleanWanted.count == 1 {
                // Single bound window: desktop-independent capture renders the full uncropped window
                // even when partly off-screen or straddling displays, with zero overlays or other apps.
                let filter = SCContentFilter(desktopIndependentWindow: target)
                let config = SCStreamConfiguration()
                config.captureResolution = .best
                config.showsCursor = false
                config.ignoreShadowsSingleWindow = true
                config.ignoreGlobalClipSingleWindow = true
                config.scalesToFit = true
                if #available(macOS 14.2, *) { config.includeChildWindows = false }
                let contentRect = filter.contentRect.isEmpty ? target.frame : filter.contentRect
                let nativeScale = filter.pointPixelScale > 0 ? CGFloat(filter.pointPixelScale) : 2.0
                let scale = Self.scale(area: contentRect.size, display: max(1, nativeScale))
                config.width = max(1, Int((contentRect.width * scale).rounded()))
                config.height = max(1, Int((contentRect.height * scale).rounded()))
                image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                shown = target.frame
            } else {
                guard let main = mainDisplay(of: target.frame, among: content.displays.map(\.frame)),
                      let display = content.displays.first(where: { $0.frame == main }) else { return .failure(.notOnScreen) }
                let filter = SCContentFilter(display: display, including: windows)
                // Only what is on the window's main display; under half of the window there, no picture.
                guard let visibleArea = visible(area: frame, window: target.frame, display: display.frame) else { return .failure(.mostlyOffDisplay) }
                let local = visibleArea.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
                guard !local.isNull, local.width >= 1, local.height >= 1 else { return .failure(.notOnScreen) }
                let native = CGFloat(CGDisplayPixelsWide(display.displayID)) / max(1, display.frame.width)
                let scale = scale(area: local.size, display: max(1, native))
                let config = SCStreamConfiguration()
                config.sourceRect = local
                config.width = max(1, Int((local.width * scale).rounded()))
                config.height = max(1, Int((local.height * scale).rounded()))
                config.showsCursor = false
                config.captureResolution = .best
                image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                shown = visibleArea
            }
            // A window that moved since its area was read: the area no longer shows what was asked for.
            let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
            guard windows.allSatisfy({ checked in
                rows.contains { row in
                    guard row[kCGWindowNumber as String] as? Int == Int(checked.windowID),
                          row[kCGWindowOwnerPID as String] as? Int == Int(pid),
                          let bounds = row[kCGWindowBounds as String] as? NSDictionary else { return false }
                    return CGRect(dictionaryRepresentation: bounds) == checked.frame
                }
            }) else { return .failure(.failed) }
            // The picture may come back at a slightly different size: masks and the map follow the real one.
            return .success((image, shown, target.frame))
        } catch {
            return .failure(CGPreflightScreenCaptureAccess() ? .failed : .screenRecording)
        }
    }
}
