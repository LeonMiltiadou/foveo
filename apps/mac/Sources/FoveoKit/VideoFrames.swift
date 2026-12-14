import AppKit
import AVFoundation

/// Reads screen recordings with AVFoundation alone: clip facts, smart keyframes and still frames.
///
/// Smart keyframes sample the clip evenly, measure how much each small greyscale sample differs from
/// the one before, and keep the start, the biggest visual changes (spaced apart) and the end.
enum VideoFrames {
    struct Clip: Equatable, Sendable {
        var duration: Double
        /// The picture size as shown, after the track's rotation.
        var size: CGSize
        var fileBytes: Int64
        var hasAudio: Bool
    }

    enum Failure: LocalizedError {
        case unreadable, noVideo, frame(Double)

        var errorDescription: String? {
            switch self {
            case .unreadable: "Couldn’t read this recording."
            case .noVideo: "This file has no video track."
            case .frame(let time): "Couldn’t read the frame at \(VideoEdits.stamp(time))."
            }
        }
    }

    /// Below this mean change (0...1) two samples count as the same picture.
    static let noiseFloor = 0.004
    /// The samples are compared at this size: enough to see a popover open, small enough to be quick.
    static let sampleSize = (width: 32, height: 20)

    // MARK: Clip

    static func clip(_ url: URL) async throws -> Clip {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0 else {
            throw Failure.unreadable
        }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo }
        let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
        let shown = CGRect(origin: .zero, size: natural).applying(transform).size
        let audio = (try? await asset.loadTracks(withMediaType: .audio).isEmpty == false) ?? false
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map(Int64.init) ?? 0
        return Clip(duration: duration, size: CGSize(width: abs(shown.width), height: abs(shown.height)),
                    fileBytes: bytes, hasAudio: audio)
    }

    /// For callers that can't await (the batch renderer runs off the main thread). Never call it on main.
    static func clipNow(_ url: URL) throws -> Clip { try wait { try await clip(url) } }

    // MARK: Smart keyframes

    /// How many evenly spaced samples to compare: about five a second, 12 to 60 in all.
    static func sampleTimes(duration: Double) -> [Double] {
        let count = min(max(Int(duration / 0.2), 12), 60)
        let last = lastTime(duration)
        return (0..<count).map { last * Double($0) / Double(count - 1) }
    }

    /// The last frame you can ask for: just before the very end.
    static func lastTime(_ duration: Double) -> Double { max(0, duration - 0.05) }

    /// Picks the start, the biggest changes and the end from per-sample change scores.
    /// `changes[i]` is how much sample `i` differs from sample `i - 1` (index 0 is ignored).
    static func pick(times: [Double], changes: [Double], duration: Double,
                     minFrames: Int = VideoEdits.minFrames, maxFrames: Int = VideoEdits.maxFrames) -> [VideoEdits.Frame] {
        guard let first = times.first, let last = times.last else { return [] }
        let gap = max(0.3, duration / Double(maxFrames * 2))
        var chosen: [(time: Double, reason: VideoEdits.Frame.Reason)] = [(first, .start)]
        if last - first >= VideoEdits.sameMoment { chosen.append((last, .end)) }
        func fits(_ time: Double, spacing: Double) -> Bool {
            chosen.allSatisfy { abs($0.time - time) >= spacing }
        }
        let ranked = times.indices.dropFirst().dropLast()
            .filter { changes.indices.contains($0) && changes[$0] > noiseFloor }
            .sorted { changes[$0] > changes[$1] }
        for i in ranked where chosen.count < maxFrames && fits(times[i], spacing: gap) {
            chosen.append((times[i], .change))
        }
        // A calm clip still gets a few evenly spaced frames, so the agent sees how it played out.
        var step = 1
        while chosen.count < minFrames && step < 8 {
            let slots = minFrames - 1 + step
            for k in 1..<slots where chosen.count < minFrames {
                let time = first + (last - first) * Double(k) / Double(slots)
                if fits(time, spacing: min(gap, VideoEdits.sameMoment * 2)) { chosen.append((time, .change)) }
            }
            step += 1
        }
        var frames: [VideoEdits.Frame] = []
        for item in chosen.sorted(by: { $0.time < $1.time }) {
            let time = VideoEdits.round(item.time)
            guard !frames.contains(where: { abs($0.time - time) < VideoEdits.sameMoment }) else { continue }
            frames.append(VideoEdits.Frame(time: time, reason: item.reason))
        }
        return frames
    }

    /// The smart keyframes for a recording: 4 to 8 frames, oldest first.
    static func keyframes(_ url: URL, duration: Double) throws -> [VideoEdits.Frame] {
        let times = sampleTimes(duration: duration)
        let samples = try images(url, at: times, maxEdge: 96, tolerance: 1.0 / 30)
        let grey = samples.map(greyscale)
        var changes = [0.0]
        for i in grey.indices.dropFirst() { changes.append(difference(grey[i - 1], grey[i])) }
        return pick(times: times, changes: changes, duration: duration)
    }

    /// A tiny greyscale copy for comparing pictures.
    static func greyscale(_ image: CGImage) -> [UInt8] {
        let (w, h) = sampleSize
        var pixels = [UInt8](repeating: 0, count: w * h)
        pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return pixels
    }

    /// Mean difference between two greyscale samples, 0 (same) to 1.
    static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        var total = 0
        for i in a.indices { total += abs(Int(a[i]) - Int(b[i])) }
        return Double(total) / Double(a.count * 255)
    }

    // MARK: Frames

    /// One frame, shown upright and scaled so its longest edge is at most `maxEdge`.
    static func image(_ url: URL, at time: Double, maxEdge: CGFloat = VideoEdits.exportLongEdge) throws -> CGImage {
        guard let image = try images(url, at: [time], maxEdge: maxEdge, tolerance: 0).first else { throw Failure.frame(time) }
        return image
    }

    /// Frames at several times, in the same order. Exact times unless `tolerance` allows a nearby frame,
    /// and a frame that can't be read exactly falls back to the nearest one.
    static func images(_ url: URL, at times: [Double], maxEdge: CGFloat, tolerance: Double) throws -> [CGImage] {
        guard !times.isEmpty else { return [] }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxEdge, height: maxEdge)
        let exact = CMTime(seconds: tolerance, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = exact
        generator.requestedTimeToleranceAfter = exact
        let requested = times.map { NSValue(time: CMTime(seconds: max(0, $0), preferredTimescale: 600)) }
        let lock = NSLock()
        var found: [Int: CGImage] = [:]
        var remaining = requested.count
        let done = DispatchSemaphore(value: 0)
        generator.generateCGImagesAsynchronously(forTimes: requested) { asked, image, _, _, _ in
            lock.lock()
            if let image, let i = requested.firstIndex(where: { $0.timeValue == asked }), found[i] == nil { found[i] = image }
            remaining -= 1
            let finished = remaining == 0
            lock.unlock()
            if finished { done.signal() }
        }
        done.wait()
        // Exact requests can miss the very last frame; take the nearest one instead.
        var result: [CGImage] = []
        for (i, time) in times.enumerated() {
            if let image = found[i] {
                result.append(image)
            } else if tolerance == 0, let near = try? images(url, at: [time], maxEdge: maxEdge, tolerance: 0.25).first {
                result.append(near)
            } else {
                throw Failure.frame(time)
            }
        }
        return result
    }

    /// The PNG an agent would get for this frame.
    static func png(_ image: CGImage) -> Data? {
        NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    /// Runs async work to completion from synchronous code that is already off the main thread.
    private static func wait<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        let done = DispatchSemaphore(value: 0)
        let box = ResultBox<T>()
        Task.detached(priority: .userInitiated) {
            do { box.result = .success(try await work()) } catch { box.result = .failure(error) }
            done.signal()
        }
        done.wait()
        return try box.result!.get()
    }
}

private final class ResultBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}
