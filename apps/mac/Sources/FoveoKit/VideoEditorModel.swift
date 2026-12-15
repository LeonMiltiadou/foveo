import AppKit
import AVFoundation
import Combine

/// One recording open in the Video Review & Pin editor: playback and the playhead, the smart keyframes,
/// pins, redactions and voice note, and the send state the Send to agent button shares.
@MainActor
final class VideoEditorModel: ObservableObject, ViewportZooming {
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
    /// The pin or redaction that Delete removes.
    @Published var selection: UUID?
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published var preparedSend: SendPopover.Session?
    @Published var isSendingDirect = false
    let voice = VoiceNote()
    /// How far the recording is zoomed and panned. Kept as you move between keyframes, so one small area
    /// can be checked across frames. Only a view transform: pins and redactions stay in frame fractions.
    @Published var viewport = Viewport()
    /// The room the picture has in the review column, in points, kept up to date by the canvas.
    var viewSize: CGSize = .zero

    static let maxUndoSteps = 100

    private var saved: VideoEdits
    private var undoStack: [VideoEdits] = []
    private var redoStack: [VideoEdits] = []
    /// The note being typed into, so one visit to a field is one undo step.
    private var typing: String?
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

    // MARK: Zoom

    /// Screen pixels per point, which Actual Size shows the recording at.
    static var pixelScale: CGFloat { NSScreen.main?.backingScaleFactor ?? 2 }
    /// The room kept around a recording that's bigger than its view.
    static let zoomMargin: CGFloat = 16

    /// The largest rect of this aspect that fits, centred.
    static func fit(aspect: CGFloat, in size: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0, aspect > 0 else { return .zero }
        var w = size.width, h = w / aspect
        if h > size.height { h = size.height; w = h * aspect }
        return CGRect(x: ((size.width - w) / 2).rounded(), y: ((size.height - h) / 2).rounded(), width: w.rounded(), height: h.rounded())
    }

    var viewportLayout: ViewportLayout {
        let fit = Self.fit(aspect: aspect, in: viewSize)
        let width = clip?.size.width ?? 0
        let actual = fit.width > 0 && width > 0 ? width / Self.pixelScale / fit.width : 1
        return ViewportLayout(fitSize: fit.size, viewSize: viewSize, margin: Self.zoomMargin, actualZoom: max(1, actual))
    }

    func viewportMetricsChanged() { objectWillChange.send() }

    var fitPercent: CGFloat {
        let width = clip?.size.width ?? 0
        return width > 0 ? Self.fit(aspect: aspect, in: viewSize).width * Self.pixelScale / width * 100 : 100
    }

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
                adopt(keyframes: frames)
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
        if let pin = edits.pins.first(where: { $0.id == selection }), abs(pin.time - t) >= 0.25 { selection = nil }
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

    /// The previous (-1) or next (+1) keyframe in the filmstrip.
    func jumpFrame(_ direction: Int) {
        pause()
        let times = edits.frames.map(\.time)
        let target = direction < 0 ? times.last { $0 < time - 0.05 } : times.first { $0 > time + 0.05 }
        if let target { seek(target) }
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
        if edits.pins.contains(where: { $0.id == selection }) { selection = nil }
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

    /// Every change to the edits goes through here, so it can be undone. Changes sharing a `typing`
    /// group (one note field) are a single step.
    private func change(typing group: String? = nil, _ body: (inout VideoEdits) -> Void) {
        var next = edits
        body(&next)
        guard next != edits else { return }
        if group == nil || group != typing {
            undoStack.append(edits)
            if undoStack.count > Self.maxUndoSteps { undoStack.removeFirst() }
        }
        typing = group
        redoStack.removeAll()
        edits = next
        updateHistory()
    }

    /// The next keystroke in a note starts a new undo step.
    func endTyping() { typing = nil }

    func undo() {
        endTyping()
        guard let last = undoStack.popLast() else { return }
        redoStack.append(edits)
        restore(last)
        ActivityLog.record(.editorUndo)
    }

    func redo() {
        endTyping()
        guard let next = redoStack.popLast() else { return }
        undoStack.append(edits)
        restore(next)
    }

    private func restore(_ snapshot: VideoEdits) {
        edits = snapshot
        focusPin = nil
        if !edits.pins.contains(where: { $0.id == selection }) && !edits.redactions.contains(where: { $0.id == selection }) {
            selection = nil
        }
        updateHistory()
        refreshThumbnailsSoon()
    }

    private func updateHistory() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    /// Keyframes picked after the editor opened aren't an edit of yours, so undo must never take them away.
    func adopt(keyframes: [VideoEdits.Frame]) {
        edits.merge(keyframes: keyframes)
        for i in undoStack.indices { undoStack[i].merge(keyframes: keyframes) }
        for i in redoStack.indices { redoStack[i].merge(keyframes: keyframes) }
    }

    /// "+ Frame": keeps the moment at the playhead.
    func addFrame() {
        pause()
        var result: (frame: VideoEdits.Frame, added: Bool)?
        let at = time
        change { result = $0.ensureFrame(at: at, reason: .manual) }
        guard let (frame, added) = result else { return }
        flash(added ? "Frame captured at \(VideoEdits.stamp(frame.time))" : "\(VideoEdits.stamp(frame.time)) is already a frame, now included")
        if added { refreshThumbnailsSoon() }
    }

    /// Drops a numbered pin at a point (frame fractions) at the current moment.
    func dropPin(x: Double, y: Double) {
        pause()
        let before = edits.frames.count
        let at = time
        var dropped: UUID?
        change { dropped = $0.addPin(at: at, x: x, y: y).id }
        selection = dropped
        focusPin = dropped
        if edits.frames.count > before { refreshThumbnailsSoon() }
    }

    func deletePin(_ id: UUID) {
        change { $0.deletePin(id) }
        if selection == id { selection = nil }
    }

    func updateNote(_ id: UUID, _ text: String) { change(typing: "pin-\(id)") { $0.updateNote(id, text) } }

    /// A redaction box (frame fractions) that covers every frame sent.
    func redact(from a: CGPoint, to b: CGPoint) {
        var added = false
        change { added = $0.addRedaction(from: a, to: b) != nil }
        if added { flash("Blacked out in every frame") }
    }

    func deleteRedaction(_ id: UUID) {
        change { $0.deleteRedaction(id) }
        if selection == id { selection = nil }
    }

    /// Removes the selected pin or redaction.
    func deleteSelection() {
        guard let id = selection else { return }
        if edits.pins.contains(where: { $0.id == id }) { deletePin(id) } else { deleteRedaction(id) }
    }

    /// Lets go of the selected pin or redaction. False when nothing was selected.
    @discardableResult
    func deselect() -> Bool {
        guard selection != nil else { return false }
        selection = nil
        return true
    }

    func toggleFrame(_ id: UUID) {
        guard let frame = edits.frames.first(where: { $0.id == id }) else { return }
        if edits.isLocked(frame) { return flash("Has a pin, always sent") }
        change { $0.toggle(id) }
    }

    func updateVoice(_ id: UUID, _ text: String) {
        change(typing: "voice-\(id)") { edits in
            guard let i = edits.voice.firstIndex(where: { $0.id == id }) else { return }
            edits.voice[i].text = text
        }
    }

    func deleteVoice(_ id: UUID) { change { $0.voice.removeAll { $0.id == id } } }

    /// Adds what the mic heard.
    func addVoice(_ phrases: [VideoEdits.VoiceSegment]) {
        change { $0.voice = ($0.voice + phrases).sorted { $0.time < $1.time } }
    }

    /// The mic toggle: talk while you replay, and the words land in the voice note.
    func toggleMic() {
        if voice.isOn { return voice.stop() }
        Task {
            await voice.start(playhead: { [weak self] in self?.time ?? 0 }) { [weak self] phrases in
                self?.addVoice(phrases)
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
