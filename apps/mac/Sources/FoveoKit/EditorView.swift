import AppKit
import SwiftUI

/// The editor: a slim toolbar, the capture floating on a dotted canvas with a one-line hint for the
/// current tool, the pin notes beside it, and a quiet status line underneath.
struct EditorView: View {
    @ObservedObject var model: EditorModel
    let canvas: CanvasView
    let copy: () -> Void
    let done: () -> Void
    @State var activity = InboxActivity()
    var inline = false
    var backTitle: String? = nil
    var beforeSend: (() -> Bool)? = nil
    var sent: (() -> Void)? = nil
    @State private var source = UsageNote()

    var body: some View {
        VStack(spacing: 0) {
            // Full toolbar when there's room, a tighter one in narrow (e.g. tiled) windows.
            ViewThatFits(in: .horizontal) {
                toolbar(compact: false)
                toolbar(compact: true)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(WindowDragArea())
            .background(MacChrome.window)

            Hairline()

            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    CanvasRepresentable(canvas: canvas)
                        .overlay {
                            GeometryReader { proxy in
                                SelectionInspector(model: model, canvas: canvas, size: proxy.size)
                            }
                        }
                        .overlay(alignment: .bottom) { ToolHint(model: model).padding(.bottom, 18) }
                    statusLine
                }
                if model.showsPins {
                    Hairline(vertical: true)
                    PinSidebar(model: model, canvas: canvas, source: sourceLine)
                        .frame(width: 264).background(MacChrome.window)
                }
            }
        }
        .studioChrome(MacChrome.window)
        .onAppear { source = Usage.read(model.shot.url) }
        .onChange(of: model.markup.pins.count) { before, after in
            if after > before { model.showsPins = true }
        }
        .onChange(of: model.tool) {
            canvas.commitText()
            canvas.window?.makeFirstResponder(canvas)
        }
    }

    /// What the capture is called: the window it was taken in, else the app, else the file name.
    private var title: String {
        source.window?.nilIfBlank ?? source.app?.nilIfBlank ?? model.shot.url.deletingPathExtension().lastPathComponent
    }

    /// "Safari  lumen.shop/checkout": where it came from, when Foveo knows.
    private var sourceLine: (app: String, detail: String)? {
        guard let app = source.app?.nilIfBlank else { return nil }
        return (app, source.window?.nilIfBlank ?? "")
    }

    /// "1440 × 900 · 2 pins · 1 redaction", plus the source when the notes are hidden.
    static func stats(size: CGSize, markup: Markup) -> String {
        let pins = markup.pins.count, redactions = markup.items.filter { $0.tool == .redact }.count
        var parts = ["\(Int(size.width)) × \(Int(size.height))"]
        if pins > 0 { parts.append("\(pins) pin\(pins == 1 ? "" : "s")") }
        if redactions > 0 { parts.append("\(redactions) redaction\(redactions == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    private var statusLine: some View {
        HStack(spacing: 8) {
            Text(Self.stats(size: model.markup.content(in: model.imageSize).size, markup: model.markup))
                .font(MacChrome.mono).foregroundStyle(MacChrome.faint)
            Spacer(minLength: 12)
            if !model.showsPins, let sourceLine { SourceLabel(app: sourceLine.app, detail: sourceLine.detail) }
            ZoomControl(model: model) { canvas.window?.makeFirstResponder(canvas) }
        }
        .lineLimit(1)
        .padding(.horizontal, 16).frame(height: 30)
        .background(MacChrome.canvas)
    }

    private func toolbar(compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 10) {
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
                .keyboardShortcut("[")
                .help("Back to \(backTitle) (⌘[)")
            } else {
                Color.clear.frame(width: 64, height: 1)  // The window's traffic lights.
            }
            ToolsGroup(model: model, canvas: canvas)
            HStack(spacing: 0) {
                ChromeIconButton(symbol: "arrow.uturn.backward", help: "Undo (⌘Z)") { canvas.commitText(); model.undo() }
                    .disabled(!model.canUndo)
                ChromeIconButton(symbol: "arrow.uturn.forward", help: "Redo (⇧⌘Z)") { canvas.commitText(); model.redo() }
                    .disabled(!model.canRedo)
            }

            Spacer(minLength: 12)
            if !compact {
                Text(title)
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(FoveoTheme.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 320)
                    .layoutPriority(-1)
                Spacer(minLength: 12)
            }

            Button(action: copy) {
                HStack(spacing: 6) {
                    Image(systemName: "doc.on.doc").font(.system(size: 12))
                    if !compact { Text("Copy"); Keycap("⌘C") }
                }
            }
            .buttonStyle(StudioButton(ghost: true))
            .help("Copy the image and notes, then close (⌘C)")
            .accessibilityLabel("Copy")
            SendToAI(
                shots: [model.shot],
                placement: .editor,
                showing: $model.sending,
                prepared: $model.preparedSend,
                busy: $model.isSendingDirect,
                beforeSend: { beforeSend?() ?? canvas.saveEdits() },
                onSent: { _, _ in (sent ?? done)() }
            )
            ChromeIconButton(symbol: "sidebar.right", help: model.showsPins ? "Hide notes" : "Show notes",
                             tint: model.showsPins ? FoveoTheme.ink : nil) {
                canvas.commitText()
                model.showsPins.toggle()
                canvas.window?.makeFirstResponder(canvas)
            }
            .accessibilityLabel("Toggle notes")
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, compact ? 10 : 14).padding(.trailing, 12)
    }
}

struct CanvasRepresentable: NSViewRepresentable {
    let canvas: CanvasView
    func makeNSView(context: Context) -> CanvasView { canvas }
    func updateNSView(_ view: CanvasView, context: Context) {}
}

/// Pin, Arrow, Box, Redact and Crop as quiet icons on one soft tray. Text and Highlighter live in the
/// Tools menu (and on T and H); when one is picked it joins the tray so you can see what's active.
private struct ToolsGroup: View {
    @ObservedObject var model: EditorModel
    let canvas: CanvasView

    var body: some View {
        let tools = Tool.primary + (Tool.secondary.contains(model.tool) ? [model.tool] : [])
        HStack(spacing: 1) {
            ForEach(tools) { tool in
                let active = model.tool == tool
                Button { model.tool = tool } label: {
                    Image(systemName: tool.symbol)
                        .font(.system(size: 13.5, weight: active ? .semibold : .regular))
                        .foregroundStyle(active ? (tool == .counter ? MacChrome.coralText : FoveoTheme.ink) : FoveoTheme.secondary)
                        .frame(width: 30, height: 26)
                        .background(active ? (tool == .counter ? MacChrome.coralTint : MacChrome.fill3) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityLabel(tool.title)
                .help("\(tool.title) (\(tool.key.uppercased()))")
            }
        }
        .padding(2)
        .background(MacChrome.fill, in: RoundedRectangle(cornerRadius: 8))
    }
}

/// "Pin  Click anywhere to drop a pin": a floating pill that names the tool, then fades.
private struct ToolHint: View {
    @ObservedObject var model: EditorModel
    @State private var visible = true

    static func text(for tool: Tool) -> String? {
        switch tool {
        case .counter: "Click anywhere to drop a pin"
        case .arrow: "Drag to point at something"
        case .rect: "Drag to frame an area"
        case .redact: "Drag over anything private"
        case .crop: "Drag to keep just this part"
        case .text: "Click to type a label"
        case .highlighter: "Drag over text to mark it"
        default: nil
        }
    }

    var body: some View {
        Group {
            if visible, let hint = Self.text(for: model.tool) {
                HStack(spacing: 7) {
                    Text(model.tool.title).fontWeight(.semibold).foregroundStyle(.white)
                    Text(hint).foregroundStyle(.white.opacity(0.66))
                }
                .font(.system(size: 12.5))
                .padding(.horizontal, 14).frame(height: 30)
                .background(Color(white: 0.16).opacity(0.92), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.12)))
                .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
                .transition(.opacity)
                .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.3), value: visible)
        .task(id: model.tool) {
            visible = true
            try? await Task.sleep(for: .seconds(3.5))
            visible = false
        }
        .onChange(of: model.markup.items.count) { visible = false }
    }
}

/// "Safari  lumen.shop/checkout".
private struct SourceLabel: View {
    let app: String
    let detail: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "macwindow").font(.system(size: 11)).foregroundStyle(MacChrome.faint)
            Text(app).font(.system(size: 11.5, weight: .medium)).foregroundStyle(FoveoTheme.secondary).fixedSize()
            if !detail.isEmpty {
                Text(detail).font(MacChrome.mono).foregroundStyle(MacChrome.faint).truncationMode(.middle)
            }
        }
        .lineLimit(1)
    }
}

/// A CleanShot-style floating inspector: colour and size for the selected mark (or the active
/// drawing tool), a calm note for redactions, and the crop size with a reset.
struct SelectionInspector: View {
    @ObservedObject var model: EditorModel
    let canvas: CanvasView
    let size: CGSize

    enum Kind: Equatable { case stroke, redaction, crop }

    /// What the inspector shows for the current selection or tool, or nil when it stays hidden.
    @MainActor static func kind(for model: EditorModel) -> Kind? {
        if let selected = model.selected {
            switch selected.tool {
            case .counter, .select, .crop: return nil
            case .redact: return .redaction
            default: return .stroke
            }
        }
        switch model.tool {
        case .crop: return model.markup.crop == nil ? nil : .crop
        case .redact: return .redaction
        case .counter, .select: return nil
        default: return .stroke
        }
    }

    var body: some View {
        if let kind = Self.kind(for: model) {
            content(kind)
                .padding(.horizontal, 10).frame(height: 36)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(FoveoTheme.border, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
                .fixedSize()
                .position(anchor(kind))
                .transition(.opacity)
                .animation(.easeOut(duration: FoveoThemeTokens.Motion.hoverMs / 1000), value: kind)
        }
    }

    /// Just above the selected mark when there is one, otherwise top centre of the canvas.
    private func anchor(_ kind: Kind) -> CGPoint {
        let half: CGFloat = 18
        let rect: CGRect? = if let selected = model.selected {
            canvas.geometry.toView(selected.bounds)
        } else if kind == .crop, let crop = model.markup.crop {
            canvas.geometry.toView(crop)
        } else {
            nil
        }
        guard let rect, rect.width.isFinite else { return CGPoint(x: size.width / 2, y: 14 + half) }
        var y = rect.minY - 14 - half
        if y < half + 6 { y = min(rect.maxY + 14 + half, size.height - half - 6) }
        let x = min(max(rect.midX, 150), max(150, size.width - 150))
        return CGPoint(x: x, y: max(half + 6, y))
    }

    @ViewBuilder
    private func content(_ kind: Kind) -> some View {
        switch kind {
        case .stroke:
            HStack(spacing: 6) {
                ForEach(RGBA.palette, id: \.self) { color in
                    Button { model.pickColor(color) } label: {
                        ColorSwatch(color: color, selected: model.color == color)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Colour")
                }
                Hairline(vertical: true).frame(height: 18).padding(.horizontal, 2)
                ForEach(StrokeSize.allCases) { stroke in
                    Button { model.pickSize(stroke) } label: {
                        Circle().fill(FoveoTheme.ink)
                            .frame(width: stroke.dotDiameter, height: stroke.dotDiameter)
                            .frame(width: 24, height: 24)
                            .background(model.strokeSize == stroke ? FoveoTheme.inset : .clear, in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("\(stroke.title) (\(stroke.key))")
                    .accessibilityLabel(stroke.title)
                }
                if model.selected != nil { deleteButton }
            }
        case .redaction:
            HStack(spacing: 8) {
                Image(systemName: "eye.slash.fill").foregroundStyle(FoveoTheme.ink)
                Text("Solid block · burned in before it leaves your Mac")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(FoveoTheme.secondary)
                if model.selected != nil { deleteButton }
            }
        case .crop:
            let crop = model.markup.content(in: model.imageSize)
            HStack(spacing: 8) {
                Image(systemName: "crop").foregroundStyle(FoveoTheme.ink)
                Text("\(Int(crop.width)) × \(Int(crop.height))")
                    .font(.system(size: 12, weight: .medium).monospacedDigit()).foregroundStyle(FoveoTheme.secondary)
                Button("Reset") { model.resetCrop() }
                    .buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(FoveoTheme.accent)
            }
        }
    }

    private var deleteButton: some View {
        Button {
            canvas.commitText()
            model.deleteSelection()
            canvas.window?.makeFirstResponder(canvas)
        } label: {
            Image(systemName: "trash").font(.system(size: 12)).foregroundStyle(FoveoTheme.secondary)
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("Delete (⌫)").accessibilityLabel("Delete")
    }
}

private struct ColorSwatch: View {
    let color: RGBA
    let selected: Bool

    var body: some View {
        Circle()
            .fill(Color(nsColor: color.ns))
            .frame(width: 14, height: 14)
            .overlay(Circle().strokeBorder(Color.primary.opacity(0.2), lineWidth: 1))
            .padding(2.5)
            .overlay(Circle().strokeBorder(selected ? FoveoTheme.ink : .clear, lineWidth: 1.5))
    }
}

/// The pin notes as calm cards: the numbered pin and where it sits, a quiet tick and trash, then the note.
private struct PinSidebar: View {
    @ObservedObject var model: EditorModel
    let canvas: CanvasView
    let source: (app: String, detail: String)?
    @FocusState private var editing: UUID?

    var body: some View {
        let pins = model.markup.pins
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Notes").font(.system(size: 13.5, weight: .semibold))
                if !pins.isEmpty {
                    Text("\(pins.count)").font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(FoveoTheme.secondary)
                        .padding(.horizontal, 6).frame(minWidth: 19, minHeight: 18)
                        .background(MacChrome.fill2, in: Capsule())
                }
                Spacer()
            }
            .padding(.horizontal, 16).frame(height: 46)
            if pins.isEmpty {
                VStack(spacing: 12) {
                    PinBadge(number: 1, size: 28)
                    Text("Drop a pin on the capture.\nEach pin gets a note here.")
                        .font(.system(size: 12.5)).multilineTextAlignment(.center)
                        .foregroundStyle(FoveoTheme.secondary).fixedSize(horizontal: false, vertical: true)
                    if model.tool != .counter {
                        Button { model.startPinning() } label: {
                            HStack(spacing: 6) { Text("Pin"); Keycap("P") }
                        }.buttonStyle(StudioButton(small: true))
                    }
                }
                .padding(22).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(spacing: 10) {
                            ForEach(pins) { pin in card(pin).id(pin.id) }
                        }
                        .padding(.horizontal, 12).padding(.bottom, 12)
                    }
                    .onChange(of: model.selection) {
                        if let id = model.selection { reader.scrollTo(id) }
                    }
                }
            }
            if let source {
                Hairline()
                SourceLabel(app: source.app, detail: source.detail)
                    .padding(.horizontal, 16).frame(maxWidth: .infinity, alignment: .leading).frame(height: 30)
            }
        }
        .onChange(of: editing) {
            model.endNoteEdit()
            if let editing {
                canvas.commitText()
                model.selectPin(editing)
            }
        }
    }

    private func card(_ pin: Annotation) -> some View {
        let locked = model.index(of: pin.id) == nil
        let selected = model.selection == pin.id
        let done = pin.done == true
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 9) {
                Button {
                    canvas.commitText()
                    model.selectPin(pin.id)
                    canvas.window?.makeFirstResponder(canvas)
                } label: {
                    PinBadge(number: pin.number, size: 22, resolved: done)
                }
                .buttonStyle(.plain).disabled(locked).accessibilityLabel("Select pin \(pin.number)")
                Text(verbatim: "\(Int(pin.start.x)), \(Int(pin.start.y))")
                    .font(MacChrome.mono).foregroundStyle(MacChrome.faint)
                Spacer(minLength: 0)
                if !locked {
                    ChromeIconButton(symbol: done ? "checkmark.circle.fill" : "checkmark.circle",
                                     help: done ? "Reopen pin \(pin.number)" : "Mark pin \(pin.number) resolved",
                                     size: 24, tint: done ? FoveoTheme.ready : nil) {
                        canvas.commitText()
                        model.toggleDone(pin.id)
                    }
                    ChromeIconButton(symbol: "trash", help: "Delete pin \(pin.number)", size: 24) {
                        canvas.commitText()
                        guard model.index(of: pin.id) != nil else { return }
                        model.selectPin(pin.id)
                        model.deleteSelection()
                        canvas.window?.makeFirstResponder(canvas)
                    }
                }
            }
            Group {
                if locked {
                    Text(pin.text.isEmpty ? "Saved into image" : pin.text).foregroundStyle(FoveoTheme.secondary)
                } else {
                    TextField("What should change here?", text: Binding(
                        get: { model.index(of: pin.id).map { model.markup.items[$0].text } ?? "" },
                        set: { model.updateNote(pin.id, text: $0) }
                    ), axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...8).focused($editing, equals: pin.id)
                    .accessibilityLabel("Note for pin \(pin.number)")
                    .onSubmit { canvas.window?.makeFirstResponder(canvas) }
                }
            }
            .font(.system(size: 13)).lineSpacing(2)
            .foregroundStyle(done ? FoveoTheme.secondary : FoveoTheme.ink)
            .strikethrough(done, color: MacChrome.faint)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 12)
        .background(selected ? MacChrome.selection : MacChrome.group, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(selected ? FoveoTheme.accent.opacity(0.7) : MacChrome.line, lineWidth: selected ? 1.5 : 1))
    }
}
