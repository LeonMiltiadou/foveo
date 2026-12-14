import AVFoundation
import Speech

/// Optional voice commentary for a recording: talk while you replay it and Foveo writes down what you
/// said, stamped with the moment in the clip. Off until you turn the mic on. Speech is recognised on
/// this Mac only (`requiresOnDeviceRecognition`), audio streams from the mic straight into the
/// recogniser and is never written to disk or sent anywhere, and only the words are kept.
@MainActor
final class VoiceNote: ObservableObject {
    enum State: Equatable {
        case off, starting, listening, finishing
    }

    @Published private(set) var state = State.off
    /// What you've said so far, while listening.
    @Published private(set) var live = ""
    /// One calm line when the voice note can't run: no permission, or no on-device speech.
    @Published var notice: String?

    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var anchors: [Anchor] = []
    private var started = Date()
    private var ticker: Timer?
    private var finish: (([VideoEdits.VoiceSegment]) -> Void)?
    private var words: [Word] = []

    var isOn: Bool { state == .starting || state == .listening }

    /// A spoken word and when it started, in seconds since the mic opened.
    struct Word: Equatable {
        var text: String
        var at: Double
        var length: Double = 0
    }

    /// Where the clip's playhead was this long after the mic opened.
    struct Anchor: Equatable {
        var audio: Double
        var video: Double
    }

    enum Notice {
        static let blocked = "Voice notes are off in this window."
        static let noSpeech = "On-device speech isn’t available on this Mac, so voice is off. Keyframes still work."
        static let speechDenied = "Speech recognition is off for Foveo. Allow it in System Settings › Privacy & Security › Speech Recognition. Keyframes still work."
        static let micDenied = "The mic is off for Foveo. Allow it in System Settings › Privacy & Security › Microphone. Keyframes still work."
        static let failed = "Couldn’t start the mic. Keyframes still work."
    }

    /// Opens the mic and starts writing down what you say. `playhead` reads the clip's current time, so
    /// each phrase is stamped with the moment you were looking at. `done` gets the phrases when it stops.
    func start(playhead: @escaping @MainActor () -> Double, done: @escaping ([VideoEdits.VoiceSegment]) -> Void) async {
        guard state == .off else { return }
        notice = nil
        // Tests and Foveo Dev never ask macOS for the mic or speech.
        guard Outside.allows("microphone") else { notice = Notice.blocked; return }
        state = .starting
        guard let recognizer = SFSpeechRecognizer(), recognizer.supportsOnDeviceRecognition else {
            return fail(Notice.noSpeech)
        }
        guard await Self.speechAllowed() else { return fail(Notice.speechDenied) }
        guard await Self.micAllowed() else { return fail(Notice.micDenied) }
        guard state == .starting else { return }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { return fail(Notice.failed) }
        // Buffers go straight to the recogniser and are dropped; nothing is recorded.
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            return fail(Notice.failed)
        }
        self.engine = engine
        self.request = request
        finish = done
        words = []
        live = ""
        started = Date()
        anchors = [Anchor(audio: 0, video: playhead())]
        ticker = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.state == .listening else { return }
                self.anchors.append(Anchor(audio: Date().timeIntervalSince(self.started), video: playhead()))
            }
        }
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let heard = result.map { result in
                result.bestTranscription.segments.map { Word(text: $0.substring, at: $0.timestamp, length: $0.duration) }
            }
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal == true || error != nil
            Task { @MainActor in self?.heard(heard, text: text, final: final) }
        }
        state = .listening
        Log.editor.info("voice.start on-device=true")
    }

    /// Closes the mic. The phrases arrive once the recogniser has finished the last words.
    func stop() {
        guard state == .listening || state == .starting else { return }
        ticker?.invalidate()
        ticker = nil
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        request?.endAudio()
        if task == nil { return reset() }
        state = .finishing
        // If the recogniser never answers, keep what was heard.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.state == .finishing else { return }
            self.complete()
        }
    }

    /// Stops at once and throws away anything not yet written down (the editor closed).
    func cancel() {
        finish = nil
        task?.cancel()
        stop()
        reset()
    }

    private func heard(_ heard: [Word]?, text: String?, final: Bool) {
        if let heard, !heard.isEmpty { words = heard }
        if let text, state == .listening { live = text }
        if final && state != .off { complete() }
    }

    private func complete() {
        let phrases = Self.phrases(words, anchors: anchors)
        let done = finish
        reset()
        Log.editor.info("voice.done phrases=\(phrases.count)")
        if !phrases.isEmpty { done?(phrases) }
    }

    private func reset() {
        ticker?.invalidate()
        ticker = nil
        task = nil
        request = nil
        engine = nil
        finish = nil
        state = .off
        live = ""
    }

    private func fail(_ message: String) {
        Log.editor.notice("voice.unavailable reason=\(message, privacy: .public)")
        notice = message
        state = .off
    }

    // MARK: Phrases

    /// Groups spoken words into short phrases, each stamped with where the clip's playhead was when the
    /// phrase began. A pause, a sentence end, or a long run of words starts a new phrase.
    nonisolated static func phrases(_ words: [Word], anchors: [Anchor], pause: Double = 0.7,
                                    maxWords: Int = 14) -> [VideoEdits.VoiceSegment] {
        var phrases: [VideoEdits.VoiceSegment] = []
        var current: [String] = []
        var startedAt = 0.0
        var lastEnd = -Double.infinity
        func flush() {
            let text = current.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { phrases.append(VideoEdits.VoiceSegment(time: VideoEdits.round(videoTime(startedAt, anchors)), text: text)) }
            current = []
        }
        for word in words {
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let ended = current.last.map { ".?!".contains($0.last ?? " ") } ?? false
            if !current.isEmpty && (word.at - lastEnd > pause || ended || current.count >= maxWords) { flush() }
            if current.isEmpty { startedAt = word.at }
            current.append(text)
            lastEnd = word.at + max(word.length, 0)
        }
        flush()
        return phrases
    }

    /// The clip time at `audio` seconds after the mic opened: the last playhead reading at or before it.
    nonisolated static func videoTime(_ audio: Double, _ anchors: [Anchor]) -> Double {
        guard let first = anchors.first else { return max(0, audio) }
        let before = anchors.last { $0.audio <= audio } ?? first
        return max(0, before.video)
    }

    // MARK: Permission

    private static func speechAllowed() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return true
        case .notDetermined:
            return await withCheckedContinuation { done in
                SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0 == .authorized) }
            }
        default: return false
        }
    }

    private static func micAllowed() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }
}
