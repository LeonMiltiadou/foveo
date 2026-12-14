import AppKit
import SwiftUI

/// The editor's contents: a slim toolbar above the canvas, a floating inspector near whatever
/// you are working on, and the pin notes beside it.
struct EditorView: View {
    @ObservedObject var model: EditorModel
    let canvas: CanvasView
    let copy: () -> Void
    let flatten: () -> Void
    let done: () -> Void
    @State var activity = InboxActivity()
    var inline = false
    var backTitle: String? = nil
    var beforeSend: (() -> Bool)? = nil
    var sent: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            // Full toolbar when there's room, a tighter one in narrow (e.g. tiled) windows.
            ViewThatFits(in: .horizontal) {
                toolbar(compact: false)
                toolbar(compact: true)
            }
            .controlSize(.regular)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(FoveoTheme.canvas)

            Hairline()

            HStack(spacing: 0) {
                CanvasRepresentable(canvas: canvas)
                    .overlay {
                        GeometryReader { proxy in
                            SelectionInspector(model: model, canvas: canvas, size: proxy.size)
                        }
                    }
                if model.showsPins {
                    Hairline(vertical: true)
                    PinSidebar(model: model, canvas: canvas)
                        .frame(width: 252).background(FoveoTheme.panel)
                }
            }
        }
        .studioChrome()
        .onChange(of: model.markup.pins.count) { before, after in
            if after > before { model.showsPins = true }
        }
        .onChange(of: model.tool) {
            canvas.commitText()
            canvas.window?.makeFirstResponder(canvas)
        }
    }

    private func toolbar(compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 10) {
            if let backTitle {
                Button(action: done) {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold))
                        if !compact { Text(backTitle).font(.callout.weight(.medium)) }
                    }
                    .padding(.horizontal, compact ? 6 : 8).frame(height: 28)
                }
                .buttonStyle(QuietButton())
                .keyboardShortcut("[")
                .help("Back to \(backTitle) (⌘[)")
                Hairline(vertical: true).frame(height: 20)
            }
            ToolsGroup(model: model, compact: compact)

            HStack(spacing: 2) {
                Button { canvas.commitText(); model.undo() } label: {
                    Image(systemName: "arrow.uturn.backward").frame(width: 26, height: 28)
                }.buttonStyle(QuietButton()).disabled(!model.canUndo).help("Undo (⌘Z)")
                Button { canvas.commitText(); model.redo() } label: {
                    Image(systemName: "arrow.uturn.forward").frame(width: 26, height: 28)
                }.buttonStyle(QuietButton()).disabled(!model.canRedo).help("Redo (⇧⌘Z)")

                Menu {
                    Button("Reset Crop") { canvas.commitText(); model.resetCrop() }
                        .disabled(model.markup.crop == nil)
                    Button("Save Edits Into Image", action: flatten)
                        .disabled(!model.markup.hasEditableMarks)
                    Divider()
                    Button("Remove All Annotations") { canvas.commitText(); model.clearAll() }
                        .disabled(model.markup.items.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 26, height: 28)
                }
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More actions")
            }

            Spacer(minLength: 8)

            Button(action: copy) {
                if compact { Image(systemName: "doc.on.doc") } else { HStack(spacing: 6) { Text("Copy"); Keycap("⌘C") } }
            }
            .buttonStyle(StudioButton(small: true))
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
            if !inline {
                Button(action: done) {
                    Text("Done").font(.callout.weight(.medium)).padding(.horizontal, 8).frame(height: 28)
                }
                .buttonStyle(QuietButton()).foregroundStyle(.secondary)
                .help("Keep edits and close (Return)")
            }
            Button {
                canvas.commitText()
                model.showsPins.toggle()
                canvas.window?.makeFirstResponder(canvas)
            } label: {
                Image(systemName: "sidebar.right")
                    .foregroundStyle(model.showsPins ? FoveoTheme.ink : FoveoTheme.secondary)
                    .frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(QuietButton(selected: model.showsPins))
            .help("Notes").accessibilityLabel("Toggle notes")
        }
        .buttonStyle(.plain).padding(.horizontal, compact ? 10 : 14)
    }
}

struct CanvasRepresentable: NSViewRepresentable {
    let canvas: CanvasView
    func makeNSView(context: Context) -> CanvasView { canvas }
    func updateNSView(_ view: CanvasView, context: Context) {}
}

/// Pin, Arrow, Box, Redact and Crop up front; Text and Highlighter tucked behind a small menu.
private struct ToolsGroup: View {
    @ObservedObject var model: EditorModel
    let compact: Bool

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Tool.primary) { tool in
                Button { model.tool = tool } label: {
                    HStack(spacing: 4) {
                        Image(systemName: tool.symbol)
                        if tool == .counter && !compact { Text("Pin") }
                    }
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: tool == .counter && !compact ? 56 : 30, height: 30)
                    .foregroundStyle(model.tool == tool ? (tool == .counter ? FoveoTheme.accent : FoveoTheme.ink)
                                                        : FoveoTheme.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(QuietButton(selected: model.tool == tool))
                .accessibilityAddTraits(model.tool == tool ? .isSelected : [])
                .accessibilityLabel(tool.title)
                .help("\(tool.title) (\(tool.key.uppercased()))")
            }
            let extra = Tool.secondary.contains(model.tool)
            Menu {
                ForEach(Tool.secondary) { tool in
                    Button { model.tool = tool } label: {
                        Label("\(tool.title) (\(tool.key.uppercased()))", systemImage: tool.symbol)
                    }
                }
            } label: {
                Image(systemName: extra ? model.tool.symbol : "ellipsis")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(extra ? FoveoTheme.ink : FoveoTheme.secondary)
                    .frame(width: 26, height: 30)
            }
            .menuIndicator(.hidden)
            .menuStyle(.borderlessButton)
            .fixedSize()
            .background(extra ? FoveoTheme.inset : .clear, in: RoundedRectangle(cornerRadius: 8))
            .help("Text and Highlighter")
            .accessibilityLabel("More tools")
        }
        .padding(3)
        .studioCard(radius: 10)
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

/// The pin notes, styled like the Chrome extension's note popover: a numbered pin, then the note.
private struct PinSidebar: View {
    @ObservedObject var model: EditorModel
    let canvas: CanvasView
    @FocusState private var editing: UUID?

    var body: some View {
        let pins = model.markup.pins
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Text("Notes").font(.system(size: 13, weight: .semibold))
                CountPill(count: pins.count)
                Spacer()
                Button { model.showsPins = false } label: {
                    Image(systemName: "xmark").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(QuietButton()).help("Hide notes").accessibilityLabel("Hide notes")
            }.padding(.horizontal, 14).frame(height: 44)
            Hairline()
            if pins.isEmpty {
                VStack(spacing: 12) {
                    PinBadge(number: 1, size: 30)
                    Text("Drop a pin on the capture.\nEach pin gets a note here.")
                        .font(.callout).multilineTextAlignment(.center)
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if model.tool != .counter {
                        Button { model.startPinning() } label: {
                            HStack(spacing: 6) { Text("Pin"); Keycap("P") }
                        }.buttonStyle(StudioButton(small: true))
                    }
                }.padding(22).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(pins) { pin in row(pin).id(pin.id) }
                        }.padding(12)
                    }.onChange(of: model.selection) {
                        if let id = model.selection { reader.scrollTo(id) }
                    }
                }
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

    private func row(_ pin: Annotation) -> some View {
        let locked = model.index(of: pin.id) == nil
        let selected = model.selection == pin.id
        return HStack(alignment: .top, spacing: 10) {
            Button {
                canvas.commitText()
                model.selectPin(pin.id)
                canvas.window?.makeFirstResponder(canvas)
            } label: {
                PinBadge(number: pin.number, size: 22)
            }.buttonStyle(.plain).disabled(locked).accessibilityLabel("Select pin \(pin.number)")
            VStack(alignment: .leading, spacing: 3) {
                if locked {
                    Text(pin.text.isEmpty ? "Saved into image" : pin.text).foregroundStyle(.secondary)
                } else {
                    TextField("What should the agent look at?", text: Binding(
                        get: { model.index(of: pin.id).map { model.markup.items[$0].text } ?? "" },
                        set: { model.updateNote(pin.id, text: $0) }
                    ), axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...8).focused($editing, equals: pin.id)
                    .accessibilityLabel("Note for pin \(pin.number)")
                    .onSubmit { canvas.window?.makeFirstResponder(canvas) }
                }
            }
            .font(.system(size: 13)).padding(.top, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !locked {
                Button {
                    canvas.commitText()
                    guard model.index(of: pin.id) != nil else { return }
                    model.selectPin(pin.id)
                    model.deleteSelection()
                    canvas.window?.makeFirstResponder(canvas)
                } label: {
                    Image(systemName: "trash").font(.caption).foregroundStyle(.tertiary).frame(width: 22, height: 22)
                }
                .buttonStyle(QuietButton()).help("Delete pin \(pin.number)").accessibilityLabel("Delete pin \(pin.number)")
            }
        }
        .padding(10)
        .studioCard(radius: FoveoThemeTokens.Radius.md, fill: FoveoTheme.card)
        .overlay(RoundedRectangle(cornerRadius: FoveoThemeTokens.Radius.md)
            .strokeBorder(selected ? FoveoTheme.accent : .clear, lineWidth: 1.5))
        .shadow(color: .black.opacity(selected ? 0.08 : 0.03), radius: selected ? 6 : 2, y: 1)
    }
}
