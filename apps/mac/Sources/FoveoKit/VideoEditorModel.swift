import AppKit
import AVFoundation
import Combine

/// One recording open in the Video Review & Pin editor: playback and the playhead, the smart keyframes,
/// pins, redactions and voice note, and the send state the Send to agent button shares.
@MainActor
final class VideoEditorModel: ObservableObject {
    enum Tool: String { case pin, redact }

    let shot: Shot
    @Published var edits: VideoEdits
    @Published private(set) var clip: VideoFrames.Clip?
    @Published var tool = Tool.pin
    @Published private(set) var time = 0.0
    @Published private(set) var playing = false
    /// The frame at the playhead, shown whenever the clip isn't playing.
    @Published private(set) var still: NSImage?
    @Published private(set) var thumbnails: [UUID: NSImage] = [:]
    /// Each frame's PNG size at send resolution, for the live size badge.
    @Published private(set) var frameBytes: [UUID: Int] = [:]
    @Published private(set) var analyzing = false
    /// A short message over the canvas: "Frame captured at 2.1s".
    @Published var toast: String?
    @Published var failure: String?
    /// The pin whose note should take the keyboard (a pin just dropped).
    @Published var focusPin: UUID?
    @Published var sending = false
    @Published var preparedSend: SendPopover.Session?
    @Published var isSendingDirect = false
    let voice = VoiceNote()

    private var saved: VideoEdits
    private var player: AVPlayer?
    private var observer: Any?
    private var stillTask: Task<Void, Never>?
    private var thumbTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var voiceChanges: AnyCancellable?
    private var loaded = false

    /// The recordings open right now, so a send picks up unsaved edits.
    private static var open: [String: VideoEditorModel] = [:]
    private static func key(_ url: URL) -> String { url.standardizedFileURL.path }

    init(shot: Shot) {
        self.shot = shot
        let edits = (try? Markup.read(for: shot.url))??.video ?? VideoEdits()
        self.edits = edits
        self.saved = edits
        voiceChanges = voice.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
    }

    static func current(for shot: Shot) -> VideoEditorModel? { open[key(shot.url)] }

    /// Registers this editor as the live one for its file.
    func attach() { Self.open[Self.key(shot.url)] = self }

    /// Stops playback and the mic, and forgets the editor. Call after `save()`.
    func detach() {
        pause()
        voice.cancel()
        if let observer { player?.removeTimeObserver(observer) }
        observer = nil
        player = nil
        stillTask?.cancel()
        thumbTask?.cancel()
        if Self.open[Self.key(shot.url)] === self { Self.open[Self.key(shot.url)] = nil }
    }

    var duration: Double { clip?.duration ?? shot.duration ?? 0 }
    var title: String { shot.url.deletingPathExtension().lastPathComponent }

    // MARK: Loading

    /// Reads the clip, picks smart keyframes the first time, and fills the filmstrip.
    func load() async {
        guard !loaded else { return }
        loaded = true
        let url = shot.url
        do {
            let clip = try await VideoFrames.clip(url)
            self.clip = clip
            if edits.needsKeyframes {
                analyzing = true
                let frames = try await Task.detached(priority: .userInitiated) {
                    try VideoFrames.keyframes(url, duration: clip.duration)
                }.value
                analyzing = false
                edits.merge(keyframes: frames)
            }
            if let first = edits.frames.first(where: { edits.isSent($0) }) { time = first.time }
            await showStill(at: time)
            await refreshThumbnails()
        } catch {
            analyzing = false
            failure = error.localizedDescription
            Log.editor.error("video.load-failed file=\(url.lastPathComponent, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
        }
    }

    /// Makes thumbnails and send-size PNGs for frames that don't have them yet, one at a time.
    func refreshThumbnails() async {
        let url = shot.url
        for frame in edits.frames where thumbnails[frame.id] == nil {
            let time = frame.time
            let made = await Task.detached(priority: .utility) { () -> (NSImage, Int)? in
                guard let image = try? VideoFrames.image(url, at: time) else { return nil }
                let bytes = VideoFrames.png(image)?.count ?? 0
                guard let small = try? VideoFrames.image(url, at: time, maxEdge: 360) else { return nil }
                return (NSImage(cgImage: small, size: NSSize(width: small.width, height: small.height)), bytes)
            }.value
            guard !Task.isCancelled else { return }
            if let made {
                thumbnails[frame.id] = made.0
                frameBytes[frame.id] = made.1
            }
        }
    }

    private func refreshThumbnailsSoon() {
        thumbTask?.cancel()
        thumbTask = Task { await refreshThumbnails() }
    }

    // MARK: Playhead

    func seek(_ to: Double) {
        let t = min(max(0, to), VideoFrames.lastTime(duration))
        time = t
        if playing {
            player?.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        } else {
            stillTask?.cancel()
            stillTask = Task { await showStill(at: t) }
        }
    }

    func step(_ by: Double) {
        pause()
        seek(VideoEdits.round(time + by))
    }

    private func showStill(at t: Double) async {
        let url = shot.url
        let image = await Task.detached(priority: .userInitiated) { try? VideoFrames.image(url, at: t) }.value
        guard !Task.isCancelled, let image, abs(time - t) < 0.001 || !playing else { return }
        still = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    /// The player for the canvas while playing.
    var avPlayer: AVPlayer? { player }

    func togglePlay() { playing ? pause() : play() }

    func play() {
        guard Outside.allows("video-playback"), duration > 0 else { return }
        if time >= VideoFrames.lastTime(duration) - 0.05 { time = 0 }
        let player = self.player ?? makePlayer()
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        player.play()
        playing = true
    }

    func pause() {
        guard playing else { return }
        player?.pause()
        playing = false
        if let now = player?.currentTime().seconds, now.isFinite { time = min(max(0, now), duration) }
        stillTask?.cancel()
        let t = time
        stillTask = Task { await showStill(at: t) }
    }

    private func makePlayer() -> AVPlayer {
        let player = AVPlayer(url: shot.url)
        player.actionAtItemEnd = .pause
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] now in
            MainActor.assumeIsolated {
                guard let self, self.playing else { return }
                let seconds = now.seconds
                guard seconds.isFinite else { return }
                self.time = min(seconds, self.duration)
                if seconds >= self.duration - 0.03 || player.rate == 0 && seconds > 0 { self.pause() }
            }
        }
        self.player = player
        return player
    }

    // MARK: Edits

    /// "+ Frame": keeps the moment at the playhead.
    func addFrame() {
        pause()
        let (frame, added) = edits.ensureFrame(at: time, reason: .manual)
        flash(added ? "Frame captured at \(VideoEdits.stamp(frame.time))" : "\(VideoEdits.stamp(frame.time)) is already a frame, now included")
        if added { refreshThumbnailsSoon() }
    }

    /// Drops a numbered pin at a point (frame fractions) at the current moment.
    func dropPin(x: Double, y: Double) {
        pause()
        let before = edits.frames.count
        let pin = edits.addPin(at: time, x: x, y: y)
        focusPin = pin.id
        if edits.frames.count > before { refreshThumbnailsSoon() }
    }

    func deletePin(_ id: UUID) { edits.deletePin(id) }

    func updateNote(_ id: UUID, _ text: String) { edits.updateNote(id, text) }

    /// A redaction box (frame fractions) that covers every frame sent.
    func redact(from a: CGPoint, to b: CGPoint) {
        if edits.addRedaction(from: a, to: b) != nil { flash("Blacked out in every frame") }
    }

    func deleteRedaction(_ id: UUID) { edits.deleteRedaction(id) }

    func toggleFrame(_ id: UUID) {
        guard let frame = edits.frames.first(where: { $0.id == id }) else { return }
        if edits.isLocked(frame) { return flash("Has a pin, always sent") }
        edits.toggle(id)
    }

    func updateVoice(_ id: UUID, _ text: String) {
        guard let i = edits.voice.firstIndex(where: { $0.id == id }) else { return }
        edits.voice[i].text = text
    }

    func deleteVoice(_ id: UUID) { edits.voice.removeAll { $0.id == id } }

    /// The mic toggle: talk while you replay, and the words land in the voice note.
    func toggleMic() {
        if voice.isOn { return voice.stop() }
        Task {
            await voice.start(playhead: { [weak self] in self?.time ?? 0 }) { [weak self] phrases in
                guard let self else { return }
                self.edits.voice = (self.edits.voice + phrases).sorted { $0.time < $1.time }
            }
        }
    }

    // MARK: Size

    var sentFrames: [VideoEdits.Frame] { edits.sentFrames }

    /// The PNGs an agent gets, in bytes: measured where known, otherwise estimated from the picture size.
    var estimatedBytes: Int {
        let size = exportSize
        let guess = Int(size.width * size.height * 0.22)
        return sentFrames.reduce(0) { $0 + (frameBytes[$1.id] ?? guess) }
    }

    /// A sent frame's size: the clip scaled so its longest edge is at most 1440 px.
    var exportSize: CGSize {
        guard let size = clip?.size, size.width > 0, size.height > 0 else { return CGSize(width: 1440, height: 900) }
        let scale = min(1, VideoEdits.exportLongEdge / max(size.width, size.height))
        return CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }

    var aspect: CGFloat {
        guard let size = clip?.size, size.width > 0, size.height > 0 else { return 16 / 10 }
        return size.width / size.height
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    /// "4 frames · ~340 KB".
    var sizeBadge: String {
        let n = sentFrames.count
        return "\(n) frame\(n == 1 ? "" : "s") · ~\(Self.bytes(Int64(estimatedBytes)))"
    }

    // MARK: Saving

    var hasChanges: Bool { edits != saved }

    /// Writes the edits to the recording's hidden sidecar. True when there was nothing to write.
    @discardableResult
    func save() -> Bool {
        guard hasChanges else { return true }
        var markup = shot.markup ?? Markup()
        markup.video = edits.isEmpty ? nil : edits
        guard shot.setMarkup(markup) else { return false }
        saved = edits
        Log.editor.info("video.save file=\(self.shot.url.lastPathComponent, privacy: .public) frames=\(self.edits.frames.count) pins=\(self.edits.pins.count) redactions=\(self.edits.redactions.count)")
        if !Outside.isInert { LibraryIndex.shared.scheduleRescan() }
        return true
    }

    func flash(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(1.6))
            if !Task.isCancelled { toast = nil }
        }
    }

    /// Puts the keyframes and a prompt with the frame list on the clipboard, without sending.
    func copy(board: NSPasteboard? = nil) async -> Bool {
        guard save() else { return false }
        let input = DesktopBatch.Input(shot)
        do {
            let batch = try await Task.detached(priority: .userInitiated) { try DesktopBatch([input], note: "") }.value
            try SendPopover.Session.write(batch, title: "Foveo screen recording", to: board ?? Clipboard.board)
            Usage.used(shot.url, how: "copy")
            flash("Copied \(batch.captures.count) frames and the prompt")
            return true
        } catch {
            flash("Couldn’t prepare the frames")
            return false
        }
    }
}
