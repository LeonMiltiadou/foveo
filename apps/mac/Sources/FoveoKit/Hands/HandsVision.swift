import CoreGraphics
import CoreText
import Foundation
import Vision

/// Display hints only. This pipeline has no resolver, dispatch or persistence API.
enum HandsVision {
    struct Candidate {
        let ref: String
        let box: CGRect // global points, top left
        let unnamed: Bool
    }

    struct Request {
        let candidates: [Candidate]
        let marks: Bool
        let budget: Int
    }

    private static let worker = DispatchQueue(label: "foveo.hands.labels", qos: .userInitiated)
    private static let warmed = HandsAtomic(0)
    private final class Job: @unchecked Sendable {
        let request = VNRecognizeTextRequest()
        let cancelled = HandsAtomic(0)
        let done = DispatchSemaphore(value: 0)
        var labels = [String: String]()
    }

    // Only the worker sees recognized strings. The caller cancels without
    // waiting for Vision to drain. A late result cannot enter another look.
    private static func labels(_ image: CGImage, controls: [Candidate], exclusions: [CGRect], valid: () -> Bool) -> [String: String] {
        let eligible = controls.filter { $0.unnamed && $0.box.width >= 24 && $0.box.height >= 12 }
        guard !eligible.isEmpty, valid() else { return [:] }
        let job = Job()
        let end = DispatchTime.now() + .milliseconds(warmed.value == 0 ? 1000 : 150)
        worker.async {
            defer { job.done.signal() }
            guard job.cancelled.value == 0, DispatchTime.now() < end else { return }
            let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            var regions = [CGRect]()
            for control in eligible {
                let box = control.box.insetBy(dx: -3, dy: -3).integral.intersection(bounds)
                guard box.width <= 640, box.height <= 200, !exclusions.contains(where: { $0.intersects(box) }) else { continue }
                if let i = regions.firstIndex(where: { prior in
                    let merged = prior.union(box)
                    return prior.intersects(box) && merged.width <= 640 && merged.height <= 200 &&
                        !exclusions.contains(where: { $0.intersects(merged) })
                }) {
                    regions[i] = regions[i].union(box)
                } else if regions.count < 4 { regions.append(box) }
            }
            job.request.recognitionLevel = .fast
            job.request.usesLanguageCorrection = false
            var ambiguous = Set<String>()
            for region in regions {
                guard job.cancelled.value == 0, DispatchTime.now() < end, let crop = image.cropping(to: region) else { break }
                let observations: [VNRecognizedTextObservation]
                do {
                    try VNImageRequestHandler(cgImage: crop, options: [:]).perform([job.request])
                    observations = job.request.results ?? []
                } catch {
                    guard job.cancelled.value == 0, DispatchTime.now() < end else { return }
                    let fallback = VNRecognizeTextRequest()
                    fallback.recognitionLevel = .fast
                    fallback.usesLanguageCorrection = false
                    fallback.usesCPUOnly = true
                    do {
                        try VNImageRequestHandler(cgImage: crop, options: [:]).perform([fallback])
                        observations = fallback.results ?? []
                    } catch { return }
                }
                warmed.value = 1
                for observation in observations {
                    let b = observation.boundingBox
                    let box = CGRect(x: region.minX + b.minX * region.width, y: region.minY + (1 - b.maxY) * region.height,
                                     width: b.width * region.width, height: b.height * region.height)
                    let matches = controls.filter { $0.box.contains(CGPoint(x: box.midX, y: box.midY)) }
                    guard matches.count == 1, let match = matches.first, match.unnamed, match.box.width >= 24, match.box.height >= 12,
                          HandsShot.overlap(box, match.box) * 2 >= box.width * box.height,
                          let candidate = observation.topCandidates(1).first, candidate.confidence >= 0.5 else { continue }
                    let word = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !word.isEmpty, word.utf16.count <= 32, word.range(of: #"^\p{L}{2,16}(?: \p{L}{1,15})?$"#, options: .regularExpression) != nil,
                          !HandsAX.privateHint(word), !ambiguous.contains(match.ref) else { continue }
                    if job.labels[match.ref] != nil {
                        ambiguous.insert(match.ref)
                        job.labels[match.ref] = nil
                    } else { job.labels[match.ref] = HandsAX.escaped(word) }
                }
            }
        }
        while valid(), DispatchTime.now() < end {
            if job.done.wait(timeout: min(end, .now() + .milliseconds(10))) == .success {
                return valid() ? job.labels : [:]
            }
        }
        job.cancelled.value = 1
        job.request.cancel()
        return [:]
    }

    static func render(_ request: Request, frame: HandsShot.MaskedFrame, area: CGRect,
                       valid: () -> Bool) -> (CGImage, [JSONObject]) {
        let image = frame.image
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let controls = request.candidates.compactMap { candidate -> Candidate? in
            let rect = candidate.box
            guard area.contains(rect), !rect.isEmpty else { return nil }
            let box = CGRect(x: (rect.minX - area.minX) * width / area.width, y: (rect.minY - area.minY) * height / area.height,
                             width: rect.width * width / area.width, height: rect.height * height / area.height)
            guard !frame.exclusions.contains(where: { $0.intersects(box.insetBy(dx: -4, dy: -4)) }) else { return nil }
            return Candidate(ref: candidate.ref, box: box, unnamed: candidate.unnamed)
        }
        let names = labels(image, controls: controls, exclusions: frame.exclusions, valid: valid)
        var hints = [JSONObject]()
        var occupied = [CGRect]()
        var remaining = request.budget
        var context: CGContext?
        if request.marks {
            context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            context?.draw(image, in: bounds)
        }
        for item in controls where hints.count < 12 && remaining >= 100 {
            var hint: JSONObject = ["ref": item.ref, "untrusted": true]
            if let label = names[item.ref] { hint["label"] = label }
            if let context {
                let rect = CGRect(x: max(0, item.box.minX - 8), y: max(0, item.box.minY - 5), width: 22, height: 22)
                guard bounds.contains(rect), !occupied.contains(where: { $0.intersects(rect) }),
                      !frame.exclusions.contains(where: { $0.intersects(rect.insetBy(dx: -3, dy: -3)) }) else { continue }
                occupied.append(rect)
                let mark = occupied.count
                let y = height - rect.maxY
                context.setFillColor(red: 0.08, green: 0.24, blue: 0.73, alpha: 1)
                context.fill(CGRect(x: rect.minX, y: y, width: 22, height: 22))
                let label = NSAttributedString(string: String(mark), attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica-Bold" as CFString, 14, nil),
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
                ])
                let line = CTLineCreateWithAttributedString(label as CFAttributedString)
                let advance = CTLineGetTypographicBounds(line, nil, nil, nil)
                context.textPosition = CGPoint(x: rect.midX - CGFloat(advance) / 2, y: y + 6)
                CTLineDraw(line, context)
                hint["mark"] = mark
            }
            if hint["mark"] != nil || hint["label"] != nil {
                hints.append(hint)
                remaining -= 100
            }
        }
        if request.marks, let marked = context?.makeImage() { return (marked, hints) }
        return (image, request.marks ? [] : hints)
    }
}
