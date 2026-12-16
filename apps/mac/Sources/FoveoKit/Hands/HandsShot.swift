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
        case screenRecording, notOnScreen, cropGone, unchecked, spansDisplays, failed

        /// The line the look's outline ends with instead of a picture: what happened, and what to do.
        var note: String {
            switch self {
            case .screenRecording:
                "(No image: Screen Recording is off for Foveo. Ask the person to turn on Foveo in System Settings > Privacy & Security > Screen & System Audio Recording, then look again. The outline above still works without it.)"
            case .notOnScreen: "(No image: the window is not on screen. Bring it forward, or look again.)"
            case .cropGone: "(No image: that ref is no longer in the window. Look again for a fresh ref.)"
            case .unchecked: "(No image: Foveo could not read every part of the window in time to black out password fields, so it took no picture. Look again, or use the outline.)"
            case .spansDisplays: "(No image: the window is not wholly on one display (it spans two, or runs off the edge). Ask the person to move it fully onto one screen, then look again, or crop to a ref.)"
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
                  menus.contains(where: { bounds.insetBy(dx: -12, dy: -12).contains($0) }) else { return nil }
            return CGWindowID(id)
        })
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

    /// A mask (global points) in the picture's pixels, bottom-left origin as Core Graphics draws.
    static func pixels(_ mask: CGRect, area: CGRect, scale: CGFloat, height: Int) -> CGRect {
        let padded = mask.insetBy(dx: -2, dy: -2)
        return CGRect(x: (padded.minX - area.minX) * scale, y: CGFloat(height) - (padded.maxY - area.minY) * scale,
                      width: padded.width * scale, height: padded.height * scale)
    }

    /// Blacks out every mask and encodes a JPEG data URL under the schema's limit, shrinking if it must.
    static func encode(_ image: CGImage, masks: [CGRect]) -> String? {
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
        for (quality, shrink) in [(0.72, 1.0), (0.55, 0.75), (0.45, 0.5), (0.4, 0.35)] {
            guard let scaled = shrink == 1 ? masked : resized(masked, by: shrink) else { continue }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { continue }
            let url = "data:image/jpeg;base64," + (data as Data).base64EncodedString()
            if url.count <= maxLength { return url }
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
    /// palettes whose password fields were read) in the picture, then masks and encodes it. Blocks the calling
    /// thread (never the main thread) until done.
    static func capture(window: CGWindowID, pid: pid_t, windows: Set<CGWindowID>, area: CGRect, masks: [CGRect]) -> Result<String, Failure> {
        guard CGPreflightScreenCaptureAccess() else { return .failure(.screenRecording) }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            box.result = await grab(window: window, pid: pid, windows: windows, area: area)
            done.signal()
        }
        guard done.wait(timeout: .now() + 5) == .success, let result = box.result else { return .failure(.failed) }
        switch result {
        case .failure(let failure): return .failure(failure)
        case .success(let (image, scale, shown)):
            let pixelMasks = masks.map { pixels($0, area: shown, scale: scale, height: image.height) }
            return encode(image, masks: pixelMasks).map { .success($0) } ?? .failure(.failed)
        }
    }

    private final class Box: @unchecked Sendable { var result: Result<(CGImage, CGFloat, CGRect), Failure>? }

    /// The picture, its pixels per point, and the part of `area` it shows (all of it, on one display).
    private static func grab(window: CGWindowID, pid: pid_t, windows wanted: Set<CGWindowID>, area: CGRect) async -> Result<(CGImage, CGFloat, CGRect), Failure> {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let target = content.windows.first(where: { $0.windowID == window }) else { return .failure(.notOnScreen) }
            let center = CGPoint(x: target.frame.midX, y: target.frame.midY)
            guard let display = content.displays.first(where: { $0.frame.contains(center) })
                ?? content.displays.first(where: { $0.frame.intersects(target.frame) }) else { return .failure(.notOnScreen) }
            // The window and its checked palettes; never another window, another app, or Foveo's own pill.
            let windows = content.windows.filter {
                wanted.contains($0.windowID) && $0.owningApplication?.processID == pid && $0.isOnScreen && $0.frame.intersects(area)
            }
            let filter = SCContentFilter(display: display, including: windows.isEmpty ? [target] : windows)
            // The whole area on one display, or no picture: a window across two, or off the edge, would come back cut.
            guard display.frame.insetBy(dx: -1, dy: -1).contains(area) else { return .failure(.spansDisplays) }
            let shown = area.intersection(display.frame)
            let local = shown.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            guard !local.isNull, local.width >= 1, local.height >= 1 else { return .failure(.notOnScreen) }
            let native = CGFloat(CGDisplayPixelsWide(display.displayID)) / max(1, display.frame.width)
            let scale = scale(area: local.size, display: max(1, native))
            let config = SCStreamConfiguration()
            config.sourceRect = local
            config.width = max(1, Int((local.width * scale).rounded()))
            config.height = max(1, Int((local.height * scale).rounded()))
            config.showsCursor = false
            config.captureResolution = .best
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            // The picture may come back at a slightly different size: masks follow the real one.
            return .success((image, CGFloat(image.width) / max(1, local.width), shown))
        } catch {
            return .failure(CGPreflightScreenCaptureAccess() ? .failed : .screenRecording)
        }
    }
}
