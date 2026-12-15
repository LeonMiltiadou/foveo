import AppKit
import AVFoundation
import SwiftUI

/// The Video Review & Pin editor: a slim toolbar, the recording on a dotted canvas with play and a
/// scrubber, the smart keyframes as a filmstrip, and pin notes plus the voice note beside it.
struct VideoEditorView: View {
    @ObservedObject var model: VideoEditorModel
    var backTitle: String? = nil
    let done: () -> Void
    var sent: (() -> Void)? = nil
    @State private var showsNotes = true

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                toolbar(compact: false)
                toolbar(compact: true)
            }
            .frame(maxWidth: .infinity).frame(height: 52)
            .background(WindowDragArea())
            .background(MacChrome.window)
            Hairline()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    review
                    statusLine
                }
                if showsNotes {
                    Hairline(vertical: true)
                    VideoNotesSidebar(model: model).frame(width: 264).background(MacChrome.window)
                }
            }
        }
        .studioChrome(MacChrome.window)
        .onAppear { DispatchQueue.main.async { leaveTextField() } }
        .task { await model.load() }
    }

    // MARK: Keys

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.subtracting([.shift, .numericPad]).isEmpty else { return .ignored }
        switch press.key {
        case .space: model.togglePlay()
        case .leftArrow: model.step(-0.1)
        case .rightArrow: model.step(0.1)
        case .escape:
            guard !model.sending else { return .ignored }
            done()
        default:
            switch press.characters.lowercased() {
            case "p": model.tool = .pin
            case "r": model.tool = .redact
            case "f": model.addFrame()
            default: return .ignored
            }
        }
        return .handled
    }

    // MARK: Toolbar

    private func toolbar(compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 8) {
            if let backTitle {
                Button(action: done) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold))
                        Text(backTitle).font(.system(size: 13, weight: .medium))
                    }
                    .foregroundStyle(FoveoTheme.secondary)
                    .padding(.horizontal, 8).frame(height: 28)
                }
                .buttonStyle(QuietButton())
                .help("Back to \(backTitle) (⌘[)")
            } else {
                Color.clear.frame(width: 64, height: 1)  // The window's traffic lights.
            }
            HStack(spacing: 2) {
                toolButton(.pin, "Pin", "mappin.and.ellipse", key: "P", compact: compact)
                toolButton(.redact, "Redact", "eye.slash", key: "R", compact: compact)
            }
            .padding(2)
            .background(MacChrome.fill, in: RoundedRectangle(cornerRadius: 8))
            Button { leaveTextField(); model.addFrame() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus.viewfinder").font(.system(size: 13))
                    if !compact { Text("+ Frame") }
                }
                .font(.system(size: 12.5, weight: .medium)).foregroundStyle(FoveoTheme.secondary)
                .padding(.horizontal, compact ? 7 : 10).frame(height: 28)
            }
            .buttonStyle(QuietButton())
            .help("Keep the frame at the playhead (F)")
            .accessibilityLabel("Add frame")

            HStack(spacing: 0) {
                ChromeIconButton(symbol: "arrow.uturn.backward", help: "Undo (⌘Z)") { leaveTextField(); model.undo() }
                    .disabled(!model.canUndo)
                ChromeIconButton(symbol: "arrow.uturn.forward", help: "Redo (⇧⌘Z)") { leaveTextField(); model.redo() }
                    .disabled(!model.canRedo)
            }

            Spacer(minLength: 12)
            if !compact {
                (Text(model.title).foregroundColor(FoveoTheme.ink)
                 + Text(" · \(VideoEdits.stamp(model.duration))").foregroundColor(FoveoTheme.tertiary))
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 300)
                    .layoutPriority(-1)
                Spacer(minLength: 12)
            }
            Button { Task { _ = await model.copy() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "doc.on.doc").font(.system(size: 12))
                    if !compact { Text("Copy") }
                }
            }
            .buttonStyle(StudioButton(ghost: true))
            .help("Copy the keyframes and a prompt with the frame list (⌘C)")
            .accessibilityLabel("Copy")
            SendToAI(
                shots: [model.shot],
                placement: .editor,
                showing: $model.sending,
                prepared: $model.preparedSend,
                busy: $model.isSendingDirect,
                beforeSend: { model.voice.stop(); return model.save() },
                onSent: { _, _ in (sent ?? done)() }
            )
            ChromeIconButton(symbol: "sidebar.right", help: showsNotes ? "Hide notes" : "Show notes",
                             tint: showsNotes ? FoveoTheme.ink : nil) { showsNotes.toggle() }
                .accessibilityLabel("Toggle notes")
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, compact ? 10 : 14).padding(.trailing, 12)
    }

    private func toolButton(_ tool: VideoEditorModel.Tool, _ title: String, _ symbol: String, key: String,
                            compact: Bool) -> some View {
        let active = model.tool == tool
        let coral = tool == .pin
        return Button { leaveTextField(); model.tool = tool } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 13, weight: active ? .semibold : .regular))
                if !compact { Text(title).font(.system(size: 12.5, weight: .medium)) }
            }
            .foregroundStyle(active ? (coral ? MacChrome.coralText : FoveoTheme.ink) : FoveoTheme.secondary)
            .padding(.horizontal, compact ? 7 : 9).frame(height: 26)
            .background(active ? (coral ? MacChrome.coralTint : MacChrome.fill3) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
        .help("\(title) (\(key))")
    }

    // MARK: Review column

    private var review: some View {
        VStack(alignment: .leading, spacing: 0) {
            VideoCanvas(model: model)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            controls.padding(.top, 12)
            if let notice = model.voice.notice {
                HStack(spacing: 7) {
                    Image(systemName: "mic.slash").font(.system(size: 11)).foregroundStyle(FoveoTheme.tertiary)
                    Text(notice).font(.system(size: 11.5)).foregroundStyle(FoveoTheme.secondary)
                        .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button { model.voice.notice = nil } label: {
                        Image(systemName: "xmark").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(FoveoTheme.tertiary)
                    }
                    .buttonStyle(.plain).accessibilityLabel("Dismiss")
                }
                .help(notice)
                .padding(.top, 8)
            }
            stripHeader.padding(.top, 12)
            Filmstrip(model: model).padding(.top, 7)
        }
        .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 12)
        .background(DotGrid())
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button { leaveTextField(); model.togglePlay() } label: {
                Image(systemName: model.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(MacChrome.window)
                    .frame(width: 30, height: 30)
                    .background(FoveoTheme.ink, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(model.playing ? "Pause (Space)" : "Play (Space)")
            .accessibilityLabel(model.playing ? "Pause" : "Play")
            (Text(VideoEdits.stamp(model.time)).foregroundColor(FoveoTheme.ink).fontWeight(.semibold)
             + Text(" / \(VideoEdits.stamp(model.duration))").foregroundColor(FoveoTheme.secondary))
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .lineLimit(1).fixedSize()
                .frame(minWidth: 82, alignment: .leading)
            Scrubber(model: model).frame(height: 26)
            MicToggle(voice: model.voice) { model.toggleMic() }
        }
    }

    private var stripHeader: some View {
        HStack(spacing: 8) {
            Text("SMART KEYFRAMES").font(.system(size: 10.5, weight: .semibold)).tracking(0.7)
                .foregroundStyle(FoveoTheme.secondary).lineLimit(1).fixedSize()
            if model.analyzing {
                ProgressView().controlSize(.mini)
                Text("Finding the moments that change").font(.system(size: 11.5)).foregroundStyle(FoveoTheme.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                Text(model.sizeBadge).foregroundStyle(MacChrome.coralText)
                if let bytes = model.clip?.fileBytes, bytes > 0 {
                    Text("\(VideoEditorModel.bytes(bytes)) .\(model.shot.url.pathExtension.lowercased())")
                        .strikethrough(color: FoveoTheme.tertiary)
                        .foregroundStyle(FoveoTheme.tertiary).fontWeight(.medium)
                }
            }
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .lineLimit(1).fixedSize()
            .padding(.horizontal, 8).frame(height: 22)
            .background(MacChrome.coralTint, in: RoundedRectangle(cornerRadius: 7))
            .help("What your agent gets: PNG keyframes instead of the video file")
        }
    }

    private var statusLine: some View {
        let sent = model.sentFrames.count, total = model.edits.frames.count
        let pins = model.edits.pins.count, boxes = model.edits.redactions.count
        var parts = ["\(sent) of \(total) frames"]
        if pins > 0 { parts.append("\(pins) pin\(pins == 1 ? "" : "s")") }
        if boxes > 0 { parts.append("\(boxes) redaction\(boxes == 1 ? "" : "s")") }
        if !model.edits.voice.isEmpty { parts.append("voice note") }
        return HStack(spacing: 8) {
            Text(parts.joined(separator: " · ")).font(MacChrome.mono).foregroundStyle(MacChrome.faint)
            Spacer(minLength: 12)
            // Gives way first, so the zoom control keeps its room in a narrow window.
            ViewThatFits(in: .horizontal) {
                Text("Works in Claude, Cursor, Codex, Gemini").font(.system(size: 11.5)).foregroundStyle(MacChrome.faint)
                Color.clear.frame(width: 0, height: 0)
            }
            ZoomControl(model: model)
        }
        .lineLimit(1)
        .padding(.horizontal, 16).frame(height: 30)
        .background(MacChrome.canvas)
    }
}

/// Takes the keyboard back from a note, so the editor's shortcuts apply again.
@MainActor private func leaveTextField() {
    guard let window = NSApp?.keyWindow, window.firstResponder is NSText else { return }
    window.makeFirstResponder(nil)
}

// MARK: - Canvas

/// The recording at the playhead, with redactions over it and the pins of this moment.
/// Click to pin (Pin) or drag to black out (Redact).
private struct VideoCanvas: View {
    @ObservedObject var model: VideoEditorModel
    @State private var drag: (start: CGPoint, end: CGPoint)?

    var body: some View {
        GeometryReader { proxy in
            let frame = zoomedFrame(in: proxy.size)
            ZStack(alignment: .topLeading) {
                // Behind the picture: listens for pinch, scroll and double-tap without taking a click.
                ViewportEvents(model: model)
                picture
                    .frame(width: frame.width, height: frame.height)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(MacChrome.line2, lineWidth: 0.5))
                    // A shadow that big is slow to draw, and the picture fills the view anyway.
                    .shadow(color: .black.opacity(model.isZoomed ? 0 : 0.22), radius: 16, y: 8)
                    .offset(x: frame.minX, y: frame.minY)
                // Takes the clicks and drags in canvas coordinates, so zooming in never lets the picture
                // reach out past the canvas and catch a click meant for the controls below.
                Color.clear.contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { value in
                            guard model.tool == .redact else { return }
                            drag = (value.startLocation, value.location)
                        }
                        .onEnded { value in finishDrag(value, in: frame) })
                marks(in: frame.size)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .offset(x: frame.minX, y: frame.minY)
                overlays(in: frame)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .clipped()
            .overlay(alignment: .topLeading) {
                let visible = frame.intersection(CGRect(origin: .zero, size: proxy.size))
                if !visible.isNull {
                    hint.padding(.bottom, 10)
                        .frame(width: visible.width, height: visible.height, alignment: .bottom)
                        .offset(x: visible.minX, y: visible.minY)
                }
            }
            .onAppear { model.viewSize = proxy.size }
            .onChange(of: proxy.size) {
                model.viewSize = proxy.size
                model.reclampViewport()
            }
        }
    }

    /// The recording's rect in the canvas: fitted and centred, then zoomed and panned.
    private func zoomedFrame(in size: CGSize) -> CGRect {
        let fit = VideoEditorModel.fit(aspect: model.aspect, in: size)
        let view = model.viewport.clamped(in: model.viewportLayout)
        let w = fit.width * view.zoom, h = fit.height * view.zoom
        return CGRect(x: (size.width - w) / 2 + view.pan.x, y: (size.height - h) / 2 + view.pan.y, width: w, height: h)
    }

    private func finishDrag(_ value: DragGesture.Value, in frame: CGRect) {
        leaveTextField()
        drag = nil
        guard frame.width > 0, frame.height > 0 else { return }
        let a = fraction(value.startLocation, in: frame), b = fraction(value.location, in: frame)
        switch model.tool {
        case .pin:
            // A click on the dotted ground around the recording isn't a pin.
            guard (0...1).contains(a.x), (0...1).contains(a.y) else { return }
            model.dropPin(x: a.x, y: a.y)
        case .redact:
            if hypot(value.translation.width, value.translation.height) < 4 {
                model.selection = nil
                model.flash("Drag over anything private to black it out")
            } else {
                model.redact(from: a, to: b)
            }
        }
    }

    /// A canvas point as a fraction of the recording, which is how pins and redactions are kept.
    private func fraction(_ point: CGPoint, in frame: CGRect) -> CGPoint {
        CGPoint(x: (point.x - frame.minX) / frame.width, y: (point.y - frame.minY) / frame.height)
    }

    @ViewBuilder private var picture: some View {
        ZStack {
            Color.black.opacity(0.85)
            if let still = model.still {
                Image(nsImage: still).resizable().interpolation(.high)
            } else if model.failure == nil {
                ProgressView().controlSize(.small)
            }
            if model.playing, let player = model.avPlayer {
                PlayerLayerView(player: player)
            }
            if let failure = model.failure {
                Text(failure).font(.system(size: 13)).foregroundStyle(.white.opacity(0.8))
            }
        }
    }

    /// Redactions over the recording, so they move and scale with it.
    private func marks(in size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(model.edits.redactions) { box in
                RedactionBlock(editing: model.tool == .redact, selected: model.selection == box.id,
                               select: { leaveTextField(); model.selection = box.id }) { model.deleteRedaction(box.id) }
                    .frame(width: box.width * size.width, height: box.height * size.height)
                    .offset(x: box.x * size.width, y: box.y * size.height)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    /// The drag in progress, and this moment's pins: in canvas points, so they stay the same size at any zoom.
    private func overlays(in frame: CGRect) -> some View {
        ZStack(alignment: .topLeading) {
            if let drag {
                let rect = CGRect(x: min(drag.start.x, drag.end.x), y: min(drag.start.y, drag.end.y),
                                  width: abs(drag.end.x - drag.start.x), height: abs(drag.end.y - drag.start.y))
                RoundedRectangle(cornerRadius: 3).fill(Color.black.opacity(0.85))
                    .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(FoveoTheme.accent, style: StrokeStyle(lineWidth: 1.5, dash: [5, 3])))
                    .frame(width: rect.width, height: rect.height)
                    .offset(x: rect.minX, y: rect.minY)
                    .allowsHitTesting(false)
            }
            let size22: CGFloat = 24
            ForEach(model.edits.pins.filter { abs($0.time - model.time) < 0.25 }) { pin in
                Button { leaveTextField(); model.selection = pin.id } label: {
                    PinBadge(number: model.edits.number(of: pin.id) ?? 0, size: size22)
                        .overlay { if model.selection == pin.id { Circle().strokeBorder(FoveoTheme.accent, lineWidth: 2).padding(-5) } }
                }
                .buttonStyle(.plain)
                .help("Pin \(model.edits.number(of: pin.id) ?? 0) at \(VideoEdits.stamp(pin.time))")
                .offset(x: frame.minX + pin.x * frame.width - size22 / 2, y: frame.minY + pin.y * frame.height - size22 / 2)
            }
        }
    }

    @ViewBuilder private var hint: some View {
        let voice = model.voice
        Group {
            if voice.state == .listening || voice.state == .starting {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("LIVE").font(.system(size: 10, weight: .semibold)).tracking(0.7).foregroundStyle(FoveoTheme.accent)
                    Text(voice.live.isEmpty ? "Listening… talk while it plays" : "“\(voice.live)”")
                        .font(.system(size: 12.5)).lineLimit(2).truncationMode(.head)
                }
            } else if let toast = model.toast {
                Text(toast).font(.system(size: 12, weight: .semibold))
            } else if model.tool == .pin {
                (Text("Pin  ").fontWeight(.semibold).foregroundColor(FoveoTheme.ink)
                 + Text("Click to pin this moment at \(VideoEdits.stamp(model.time))").foregroundColor(FoveoTheme.secondary))
                    .font(.system(size: 11.5))
            } else {
                (Text("Redact  ").fontWeight(.semibold).foregroundColor(FoveoTheme.ink)
                 + Text("Drag to black out an area in every frame").foregroundColor(FoveoTheme.secondary))
                    .font(.system(size: 11.5))
            }
        }
        .lineLimit(2)
        .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 28)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(MacChrome.line2, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        .frame(maxWidth: 520)
        .padding(.horizontal, 12)
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.18), value: model.toast)
    }
}

/// A solid black block. In Redact mode it shows a small remove button.
private struct RedactionBlock: View {
    let editing: Bool
    let selected: Bool
    let select: () -> Void
    let remove: () -> Void
    @State private var hover = false

    var body: some View {
        Rectangle().fill(Color(red: 0.04, green: 0.04, blue: 0.045))
            .overlay(alignment: .topTrailing) {
                if editing && hover {
                    Button(action: remove) {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 18, height: 18).background(Color.white.opacity(0.18), in: Circle())
                    }
                    .buttonStyle(.plain).padding(4).help("Remove this redaction")
                }
            }
            .overlay { if selected { Rectangle().strokeBorder(FoveoTheme.accent, lineWidth: 2) } }
            .onTapGesture(perform: select)
            .onHover { hover = $0 }
            .contextMenu { Button("Remove Redaction", action: remove) }
            .accessibilityLabel("Redaction")
    }
}

/// AVPlayer's picture while the clip plays.
private struct PlayerLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view.layer as? AVPlayerLayer)?.player = player
    }
}

/// The calm dotted backdrop of the editor canvas.
struct DotGrid: View {
    var body: some View {
        Canvas { context, size in
            let dot = Color(nsColor: MacChrome.canvasDotNS)
            var path = Path()
            for x in stride(from: 7.0, to: size.width, by: 14) {
                for y in stride(from: 7.0, to: size.height, by: 14) {
                    path.addEllipse(in: CGRect(x: x - 1, y: y - 1, width: 2, height: 2))
                }
            }
            context.fill(path, with: .color(dot))
        }
        .background(MacChrome.canvas)
        .allowsHitTesting(false)
    }
}

// MARK: - Controls

/// The scrubber: a rail with coral ticks for keyframes (grey when left out) and dots for pins.
private struct Scrubber: View {
    @ObservedObject var model: VideoEditorModel

    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width, d = max(model.duration, 0.001)
            let x = { (t: Double) in CGFloat(min(max(t / d, 0), 1)) * w }
            ZStack(alignment: .leading) {
                Capsule().fill(MacChrome.fill2).frame(height: 4)
                Capsule().fill(FoveoTheme.ink.opacity(0.55)).frame(width: x(model.time), height: 4)
                ForEach(model.edits.frames) { frame in
                    let sent = model.edits.isSent(frame)
                    RoundedRectangle(cornerRadius: 1)
                        .fill(sent ? FoveoTheme.accent.opacity(0.75) : FoveoTheme.tertiary.opacity(0.5))
                        .frame(width: 2, height: 10)
                        .offset(x: x(frame.time) - 1)
                }
                ForEach(model.edits.pins) { pin in
                    Circle().fill(FoveoTheme.accent).frame(width: 7, height: 7)
                        .overlay(Circle().strokeBorder(MacChrome.canvas, lineWidth: 1.5).padding(-1.5))
                        .offset(x: x(pin.time) - 3.5, y: -8.5)
                }
                Circle().fill(.white)
                    .overlay(Circle().strokeBorder(.black.opacity(0.2), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
                    .frame(width: 14, height: 14)
                    .offset(x: x(model.time) - 7)
            }
            .frame(height: proxy.size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                model.pause()
                model.seek(Double(min(max(value.location.x / max(w, 1), 0), 1)) * d)
            }.onEnded { _ in leaveTextField() })
        }
        .accessibilityElement()
        .accessibilityLabel("Scrub")
        .accessibilityValue(VideoEdits.stamp(model.time))
        .accessibilityAdjustableAction { direction in
            model.step(direction == .increment ? 0.1 : -0.1)
        }
    }
}

/// The opt-in mic: off until you turn it on. Talk while you replay and the words are written down on this Mac.
private struct MicToggle: View {
    @ObservedObject var voice: VoiceNote
    let toggle: () -> Void
    @State private var hover = false

    var body: some View {
        let on = voice.isOn
        Button(action: toggle) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: on ? "mic.fill" : "mic.slash")
                    .font(.system(size: 13))
                    .foregroundStyle(on ? FoveoTheme.ink : (hover ? FoveoTheme.ink : FoveoTheme.secondary))
                    .frame(width: 30, height: 30)
                    .background(on || hover ? MacChrome.fill2 : .clear, in: RoundedRectangle(cornerRadius: 8))
                if voice.state == .listening {
                    Circle().fill(FoveoTheme.accent).frame(width: 7, height: 7).offset(x: -3, y: 3)
                }
                if voice.state == .finishing || voice.state == .starting {
                    ProgressView().controlSize(.mini).frame(width: 30, height: 30)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(on ? "Stop the voice note" : "Voice note: talk while it plays, transcribed on this Mac. Audio never leaves it.")
        .accessibilityLabel(on ? "Stop voice note" : "Start voice note")
    }
}

// MARK: - Filmstrip

private struct Filmstrip: View {
    @ObservedObject var model: VideoEditorModel

    var body: some View {
        let width = Self.tileWidth
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(model.edits.frames) { frame in
                        FrameTile(model: model, frame: frame, width: width) {
                            model.pause()
                            model.seek(frame.time)
                            leaveTextField()
                        }
                        .id(frame.id)
                    }
                }
                .padding(3)
            }
            .onChange(of: model.edits.frames.count) {
                if let current = model.edits.frames.min(by: { abs($0.time - model.time) < abs($1.time - model.time) }) {
                    withAnimation(.easeOut(duration: 0.2)) { reader.scrollTo(current.id) }
                }
            }
        }
        .frame(height: (Self.tileWidth / max(model.aspect, 0.5)).rounded() + 34)
    }

    static let tileWidth: CGFloat = 150
}

private struct FrameTile: View {
    @ObservedObject var model: VideoEditorModel
    let frame: VideoEdits.Frame
    let width: CGFloat
    let select: () -> Void

    var body: some View {
        let pins = model.edits.pins(on: frame)
        let locked = !pins.isEmpty
        let sent = frame.included || locked
        let current = abs(frame.time - model.time) < 0.06
        let height = (width / model.aspect).rounded()
        VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .topLeading) {
                Group {
                    if let thumb = model.thumbnails[frame.id] {
                        Image(nsImage: thumb).resizable().interpolation(.high)
                    } else {
                        Rectangle().fill(MacChrome.fill2).overlay(ProgressView().controlSize(.mini))
                    }
                }
                .frame(width: width, height: height)
                ForEach(model.edits.redactions) { box in
                    Rectangle().fill(Color.black)
                        .frame(width: box.width * width, height: box.height * height)
                        .offset(x: box.x * width, y: box.y * height)
                }
                ForEach(pins) { pin in
                    Circle().fill(FoveoTheme.accent).frame(width: 7, height: 7)
                        .overlay(Circle().strokeBorder(.white, lineWidth: 1))
                        .offset(x: pin.x * width - 3.5, y: pin.y * height - 3.5)
                }
            }
            .frame(width: width, height: height, alignment: .topLeading)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .saturation(sent ? 1 : 0)
            .opacity(sent ? 1 : 0.38)
            .overlay(RoundedRectangle(cornerRadius: 7)
                .strokeBorder(current ? FoveoTheme.accent : MacChrome.line2, lineWidth: current ? 2 : 1))
            .overlay(alignment: .topLeading) {
                if locked {
                    Circle().fill(FoveoTheme.accent).frame(width: 8, height: 8)
                        .overlay(Circle().strokeBorder(.white, lineWidth: 1.5).padding(-1.5)).padding(5)
                }
            }
            .overlay(alignment: .topTrailing) { includeButton(sent: sent, locked: locked).padding(4) }
            HStack(spacing: 5) {
                Text(VideoEdits.stamp(frame.time)).font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(FoveoTheme.ink)
                Text(locked ? "Pinned" : frame.reason.title).font(.system(size: 10.5)).foregroundStyle(FoveoTheme.tertiary)
                    .lineLimit(1)
            }
            .opacity(sent ? 1 : 0.38)
        }
        .frame(width: width)
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .help("Jump to \(VideoEdits.stamp(frame.time))")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Frame at \(VideoEdits.stamp(frame.time))\(sent ? ", sent" : ", left out")")
    }

    private func includeButton(sent: Bool, locked: Bool) -> some View {
        Button { model.toggleFrame(frame.id) } label: {
            Image(systemName: "checkmark").font(.system(size: 8.5, weight: .heavy))
                .foregroundStyle(locked ? Color.white : sent ? MacChrome.window : Color.clear)
                .frame(width: 17, height: 17)
                .background(locked ? FoveoTheme.accent : sent ? FoveoTheme.ink : Color.white.opacity(0.85), in: Circle())
                .overlay(Circle().strokeBorder(sent || locked ? Color.clear : Color.black.opacity(0.35), lineWidth: 1.5))
                .shadow(color: .black.opacity(0.3), radius: 1.5, y: 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(locked ? "Has a pin, always sent" : sent ? "Leave this frame out" : "Include this frame")
        .accessibilityLabel(locked ? "Pinned frame, always sent" : sent ? "Exclude frame" : "Include frame")
    }
}

// MARK: - Sidebar

/// Pin notes with their moment, and the editable voice note.
private struct VideoNotesSidebar: View {
    @ObservedObject var model: VideoEditorModel
    @FocusState private var editing: UUID?
    @FocusState private var speaking: UUID?

    var body: some View {
        let pins = model.edits.pins
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Notes").font(.system(size: 13.5, weight: .semibold))
                if !pins.isEmpty { CountPill(count: pins.count) }
                Spacer()
                Text("pins carry their time").font(.system(size: 10.5)).foregroundStyle(MacChrome.faint).lineLimit(1)
            }
            .padding(.horizontal, 16).frame(height: 46)
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 10) {
                        if pins.isEmpty { empty }
                        ForEach(pins) { pin in card(pin).id(pin.id) }
                        if !model.edits.voice.isEmpty || model.voice.state != .off { voiceCard }
                    }
                    .padding(.horizontal, 12).padding(.bottom, 12)
                }
                .onChange(of: model.focusPin) {
                    guard let id = model.focusPin else { return }
                    reader.scrollTo(id)
                    editing = id
                    model.focusPin = nil
                }
                .onChange(of: model.selection) {
                    if let id = model.selection, pins.contains(where: { $0.id == id }) { reader.scrollTo(id) }
                }
                // Each visit to a note is its own undo step.
                .onChange(of: editing) {
                    model.endTyping()
                    if let editing { model.selection = editing }
                }
                .onChange(of: speaking) { model.endTyping() }
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 12) {
            PinBadge(number: 1, size: 28)
            Text("Scrub to a moment and click the frame.\nEach pin keeps its time.")
                .font(.system(size: 12.5)).multilineTextAlignment(.center)
                .foregroundStyle(FoveoTheme.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 26).frame(maxWidth: .infinity)
    }

    private func card(_ pin: VideoEdits.Pin) -> some View {
        let number = model.edits.number(of: pin.id) ?? 0
        let here = abs(pin.time - model.time) < 0.06
        let picked = editing == pin.id || model.selection == pin.id
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                PinBadge(number: number, size: 22)
                TimeChip(time: pin.time) { model.pause(); model.seek(pin.time) }
                Spacer(minLength: 0)
                ChromeIconButton(symbol: "trash", help: "Delete pin \(number)", size: 24) {
                    leaveTextField()
                    model.deletePin(pin.id)
                }
            }
            TextField("What should change here?", text: Binding(
                get: { model.edits.pins.first { $0.id == pin.id }?.note ?? "" },
                set: { model.updateNote(pin.id, $0) }
            ), axis: .vertical)
            .textFieldStyle(.plain).lineLimit(1...8).focused($editing, equals: pin.id)
            .font(.system(size: 13)).lineSpacing(2)
            .accessibilityLabel("Note for pin \(number)")
            .onSubmit { leaveTextField() }
        }
        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 12)
        .background(here ? MacChrome.selection : MacChrome.group, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(picked ? FoveoTheme.accent.opacity(0.7) : MacChrome.line, lineWidth: picked ? 1.5 : 1))
        .contentShape(Rectangle())
        .onTapGesture {
            leaveTextField()
            model.pause()
            model.seek(pin.time)
            model.selection = pin.id
        }
    }

    private var voiceCard: some View {
        let segments = model.edits.voice
        let now = segments.lastIndex { model.time >= $0.time - 0.05 }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "mic").font(.system(size: 12, weight: .semibold)).foregroundStyle(FoveoTheme.accent)
                Text("Voice note").font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Text(model.voice.state == .listening ? "listening" : "editable")
                    .font(.system(size: 10.5)).foregroundStyle(MacChrome.faint)
            }
            ForEach(Array(segments.enumerated()), id: \.element.id) { i, segment in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    TimeChip(time: segment.time, small: true) { model.pause(); model.seek(segment.time) }
                    TextField("", text: Binding(
                        get: { model.edits.voice.first { $0.id == segment.id }?.text ?? "" },
                        set: { model.updateVoice(segment.id, $0) }
                    ), axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...6).focused($speaking, equals: segment.id)
                    .font(.system(size: 12.5)).lineSpacing(3)
                    .foregroundStyle(i == now ? FoveoTheme.ink : FoveoTheme.secondary)
                    .accessibilityLabel("Voice note at \(VideoEdits.stamp(segment.time))")
                }
                .contextMenu { Button("Delete Phrase") { model.deleteVoice(segment.id) } }
            }
            if model.voice.state == .listening && !model.voice.live.isEmpty {
                Text(model.voice.live).font(.system(size: 12.5)).foregroundStyle(FoveoTheme.tertiary).lineLimit(3)
            } else if segments.isEmpty {
                Text(model.voice.state == .finishing ? "Writing it down…" : "Listening… talk while it plays.")
                    .font(.system(size: 12.5)).foregroundStyle(FoveoTheme.tertiary)
            }
            HStack(spacing: 5) {
                Image(systemName: "lock").font(.system(size: 10))
                Text("On-device · stays local · audio never sent")
            }
            .font(.system(size: 10.5)).foregroundStyle(FoveoTheme.tertiary)
            .padding(.top, 2)
        }
        .padding(10)
        .background(MacChrome.group, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(MacChrome.line, lineWidth: 1))
    }
}

/// "2.1s" as a small chip that jumps the scrubber to that moment.
private struct TimeChip: View {
    let time: Double
    var small = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(VideoEdits.stamp(time))
                .font(.system(size: small ? 10 : 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(hover ? MacChrome.coralText : FoveoTheme.ink)
                .padding(.horizontal, 6).frame(height: small ? 18 : 20)
                .background(hover ? MacChrome.coralTint : MacChrome.fill2, in: RoundedRectangle(cornerRadius: 6))
                .fixedSize()
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Jump to \(VideoEdits.stamp(time))")
        .accessibilityLabel("Jump to \(VideoEdits.stamp(time))")
    }
}
