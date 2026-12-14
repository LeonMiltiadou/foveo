import CoreGraphics
import Foundation

/// Everything you add to a screen recording: the keyframes to send, timestamped pins, redactions that
/// cover every frame, and an optional on-device voice note. Kept in the recording's hidden sidecar
/// (see `Markup.video`), so the original `.mov` is never touched.
///
/// Positions are fractions of the frame (0...1, origin top-left), so they hold at any export size.
struct VideoEdits: Codable, Equatable {
    struct Frame: Codable, Equatable, Identifiable {
        enum Reason: String, Codable {
            case start, change, end, manual, pinned

            var title: String {
                switch self {
                case .start: "Start"
                case .change: "Change"
                case .end: "End"
                case .manual: "Manual"
                case .pinned: "Pinned"
                }
            }
        }

        var id = UUID()
        var time: Double
        var reason: Reason
        var included = true
    }

    struct Pin: Codable, Equatable, Identifiable {
        var id = UUID()
        var time: Double
        var x: Double
        var y: Double
        var note = ""
    }

    struct Redaction: Codable, Equatable, Identifiable {
        var id = UUID()
        var x: Double
        var y: Double
        var width: Double
        var height: Double

        var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }

    struct VoiceSegment: Codable, Equatable, Identifiable {
        var id = UUID()
        var time: Double
        var text: String
    }

    var frames: [Frame] = []
    /// Always in time order, so a pin's number is its place in this list, here and in the batch.
    var pins: [Pin] = []
    var redactions: [Redaction] = []
    var voice: [VoiceSegment] = []

    /// Frames closer than this are the same moment.
    static let sameMoment = 0.15
    static let minFrames = 4
    static let maxFrames = 8
    /// The longest edge of a frame sent to an agent: small enough for a quick batch, big enough for crisp UI text.
    static let exportLongEdge: CGFloat = 1440

    var isEmpty: Bool { frames.isEmpty && pins.isEmpty && redactions.isEmpty && voice.isEmpty }

    /// Times shown to people and agents: one decimal, "2.1s".
    static func stamp(_ time: Double) -> String { String(format: "%.1fs", (time * 10).rounded() / 10) }

    static func round(_ time: Double) -> Double { (time * 10).rounded() / 10 }

    // MARK: Frames

    /// The frame a pin belongs to: the nearest one in time.
    func frameIndex(for pin: Pin) -> Int? {
        frames.indices.min { abs(frames[$0].time - pin.time) < abs(frames[$1].time - pin.time) }
    }

    func pins(on frame: Frame) -> [Pin] {
        pins.filter { pin in frameIndex(for: pin).map { frames[$0].id == frame.id } ?? false }
    }

    /// A frame with a pin is always sent, so a pin never points at a frame the agent can't see.
    func isLocked(_ frame: Frame) -> Bool { !pins(on: frame).isEmpty }

    func isSent(_ frame: Frame) -> Bool { frame.included || isLocked(frame) }

    /// What goes to the agent, oldest first.
    var sentFrames: [Frame] { frames.filter(isSent).sorted { $0.time < $1.time } }

    /// True until the smart keyframes have been picked (pins alone add only their own frames).
    var needsKeyframes: Bool { !frames.contains { $0.reason == .start } }

    /// Adds picked keyframes beside the frames already kept, skipping any at the same moment.
    mutating func merge(keyframes: [Frame]) {
        for frame in keyframes where !frames.contains(where: { abs($0.time - frame.time) < Self.sameMoment }) {
            frames.append(frame)
        }
        frames.sort { $0.time < $1.time }
    }

    /// The frame at `time`, added if there isn't one within `sameMoment`, and included either way.
    @discardableResult
    mutating func ensureFrame(at time: Double, reason: Frame.Reason) -> (frame: Frame, added: Bool) {
        let time = max(0, Self.round(time))
        if let i = frames.firstIndex(where: { abs($0.time - time) < Self.sameMoment }) {
            frames[i].included = true
            return (frames[i], false)
        }
        let frame = Frame(time: time, reason: reason)
        frames.append(frame)
        frames.sort { $0.time < $1.time }
        return (frame, true)
    }

    /// Include or leave out a frame. Pinned frames stay in.
    mutating func toggle(_ id: UUID) {
        guard let i = frames.firstIndex(where: { $0.id == id }), !isLocked(frames[i]) else { return }
        frames[i].included.toggle()
    }

    // MARK: Pins

    /// Drops a pin at a moment and makes sure a frame there goes to the agent.
    @discardableResult
    mutating func addPin(at time: Double, x: Double, y: Double, note: String = "") -> Pin {
        let time = max(0, Self.round(time))
        ensureFrame(at: time, reason: .pinned)
        let pin = Pin(time: time, x: min(max(x, 0), 1), y: min(max(y, 0), 1), note: note)
        let at = pins.firstIndex { $0.time > time } ?? pins.endIndex
        pins.insert(pin, at: at)
        return pin
    }

    func number(of id: UUID) -> Int? { pins.firstIndex { $0.id == id }.map { $0 + 1 } }

    mutating func updateNote(_ id: UUID, _ text: String) {
        guard let i = pins.firstIndex(where: { $0.id == id }) else { return }
        pins[i].note = text
    }

    mutating func deletePin(_ id: UUID) { pins.removeAll { $0.id == id } }

    // MARK: Redactions

    /// A box in frame fractions, clamped to the frame. Tiny drags are ignored.
    @discardableResult
    mutating func addRedaction(from a: CGPoint, to b: CGPoint) -> Redaction? {
        let x0 = min(max(min(a.x, b.x), 0), 1), x1 = min(max(max(a.x, b.x), 0), 1)
        let y0 = min(max(min(a.y, b.y), 0), 1), y1 = min(max(max(a.y, b.y), 0), 1)
        guard x1 - x0 > 0.005, y1 - y0 > 0.005 else { return nil }
        let box = Redaction(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        redactions.append(box)
        return box
    }

    mutating func deleteRedaction(_ id: UUID) { redactions.removeAll { $0.id == id } }

    // MARK: What the agent reads

    /// The voice note as one line: "[1.4s] When I click Upgrade, [2.1s] the popover flashes…".
    var transcript: String {
        voice.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { "[\(Self.stamp($0.time))] \($0.text.trimmingCharacters(in: .whitespacesAndNewlines))" }
            .joined(separator: " ")
    }

    /// The batch note lines for this recording, its frames numbered from `firstFrame` (1-based).
    func summary(duration: Double, firstFrame: Int = 1) -> String {
        let sent = sentFrames
        let index = sent.enumerated().map { "Frame \(firstFrame + $0.offset): \(Self.stamp($0.element.time))" }
        var lines = ["Screen recording · \(Self.stamp(duration)) · \(sent.count) keyframe\(sent.count == 1 ? "" : "s")"]
        if !index.isEmpty { lines.append(index.joined(separator: " · ")) }
        if !redactions.isEmpty {
            lines.append("\(redactions.count) redaction\(redactions.count == 1 ? "" : "s") burned into every frame")
        }
        let voice = transcript
        if !voice.isEmpty { lines.append("Voice note (on-device): \(voice)") }
        return lines.joined(separator: "\n")
    }
}
