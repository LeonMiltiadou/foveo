import AppKit
import SwiftUI

/// The editor window's contents: the toolbar above the canvas.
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
                toolbar(compact: true, toolsMenu: true)
            }
            .controlSize(.regular)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(FoveoTheme.canvas)

            Hairline()

            HStack(spacing: 0) {
                CanvasRepresentable(canvas: canvas)
                if model.showsPins {
                    Hairline(vertical: true)
                    PinSidebar(model: model, canvas: canvas)
                        .frame(width: 244).background(FoveoTheme.panel)
                }
            }
        }
        .studioChrome()
        .modifier(ObserveInbox(activity: activity, enabled: !inline))
        .onChange(of: model.markup.pins.count) { before, after in
            if after > before { model.showsPins = true }
        }
        .onChange(of: model.tool) {
            canvas.commitText()
            canvas.window?.makeFirstResponder(canvas)
        }
    }

    private func toolbar(compact: Bool, toolsMenu: Bool = false) -> some View {
        HStack(spacing: compact ? 6 : 10) {
            if let backTitle {
                Button(action: done) {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold))
                        if !toolsMenu { Text(backTitle).font(.callout.weight(.medium)) }
                    }
                    .padding(.horizontal, toolsMenu ? 6 : 8).frame(height: 28)
                }
                .buttonStyle(QuietButton())
                .keyboardShortcut("[")
                .help("Back to \(backTitle) (⌘[)")
                Hairline(vertical: true).frame(height: 20)
            }
            ToolsGroup(model: model, compact: toolsMenu)
            let formatTool = model.selected?.tool ?? model.tool
            if formatTool != .counter && formatTool != .redact {
                Hairline(vertical: true).frame(height: 20)
                PaletteGroup(model: model, compact: compact)
                Hairline(vertical: true).frame(height: 20)
                SizeGroup(model: model)
            }

            Spacer(minLength: 8)

            HStack(spacing: 2) {
                Button { canvas.commitText(); model.undo() } label: {
                    Image(systemName: "arrow.uturn.backward").frame(width: 26, height: 28)
                }.buttonStyle(QuietButton()).disabled(!model.canUndo).help("Undo (⌘Z)")
                Button { canvas.commitText(); model.redo() } label: {
                    Image(systemName: "arrow.uturn.forward").frame(width: 26, height: 28)
                }.buttonStyle(QuietButton()).disabled(!model.canRedo).help("Redo (⇧⌘Z)")

                Menu {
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

            if !inline && !toolsMenu {
                ConnectionButton(activity: activity).frame(maxWidth: 152)
            }
            Button(action: copy) {
                if toolsMenu { Image(systemName: "doc.on.doc") } else { HStack(spacing: 5) { Text("Copy"); Keycap("⌘C") } }
            }
            .buttonStyle(StudioButton(small: true))
            .help("Copy with annotations and close (⌘C)")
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
            Hairline(vertical: true).frame(height: 20)
            Button {
                canvas.commitText()
                model.showsPins.toggle()
                canvas.window?.makeFirstResponder(canvas)
            } label: {
                Image(systemName: "sidebar.right")
                    .foregroundStyle(model.showsPins ? FoveoTheme.accent : FoveoTheme.secondary)
                    .frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(QuietButton(selected: model.showsPins))
            .help("Pins & Notes").accessibilityLabel("Toggle Pins & Notes")
        }
        .buttonStyle(.plain).padding(.horizontal, compact ? 10 : 14)
    }
}

struct CanvasRepresentable: NSViewRepresentable {
    let canvas: CanvasView
    func makeNSView(context: Context) -> CanvasView { canvas }
    func updateNSView(_ view: CanvasView, context: Context) {}
}

private struct ToolsGroup: View {
    @ObservedObject var model: EditorModel
    let compact: Bool

    var body: some View {
        if compact {
            Menu {
                ForEach(Tool.offered) { tool in
                    Button { model.tool = tool } label: { Label("\(tool.title) (\(tool.key.uppercased()))", systemImage: tool.symbol) }
                }
            } label: {
                Label(model.tool.title, systemImage: model.tool.symbol)
            }
            .fixedSize()
            .help("Drawing tools")
        } else {
            HStack(spacing: 2) {
                ForEach(Tool.offered) { tool in
                    Button {
                        model.tool = tool
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: tool.symbol)
                            if tool == .counter { Text("Pin") }
                        }
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: tool == .counter ? 55 : 29, height: 30)
                        .foregroundStyle(model.tool == tool ? FoveoTheme.ink : FoveoTheme.secondary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(QuietButton(selected: model.tool == tool))
                    .accessibilityAddTraits(model.tool == tool ? .isSelected : [])
                    .accessibilityLabel(tool.title)
                    .help("\(tool.title) (\(tool.key.uppercased()))")
                }
            }
            .padding(3)
            .studioCard(radius: 10)
        }
    }
}

private struct Swatch: View {
    let color: RGBA
    let selected: Bool

    var body: some View {
        Circle()
            .fill(Color(nsColor: color.ns))
            .frame(width: 13, height: 13)
            .overlay(Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 1))
            .padding(2.5)
            .overlay(Circle().strokeBorder(selected ? FoveoTheme.ink : .clear, lineWidth: 1.5))
    }
}

private struct PaletteGroup: View {
    @ObservedObject var model: EditorModel
    let compact: Bool
    @State private var open = false

    var body: some View {
        if compact {
            Button { if Outside.allows("editor-palette") { open.toggle() } } label: { Swatch(color: model.color, selected: true) }
                .buttonStyle(.plain)
                .help("Colour")
                .popover(isPresented: $open, arrowEdge: .bottom) {
                    HStack(spacing: 5) { swatches }.padding(10)
                }
        } else {
            HStack(spacing: 5) { swatches }
        }
    }

    private var swatches: some View {
        ForEach(RGBA.palette, id: \.self) { c in
            Button {
                model.pickColor(c)
                open = false
            } label: {
                Swatch(color: c, selected: model.color == c)
            }
            .buttonStyle(.plain)
        }
    }
}

private struct SizeGroup: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        HStack(spacing: 2) {
            ForEach(StrokeSize.allCases) { size in
                Button {
                    model.pickSize(size)
                } label: {
                    Circle()
                        .fill(Color.primary)
                        .frame(width: size.dotDiameter, height: size.dotDiameter)
                        .frame(width: 24, height: 24)
                        .background(RoundedRectangle(cornerRadius: 6).fill(model.strokeSize == size ? FoveoTheme.inset : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(size.title) (\(size.key))")
            }
        }
    }
}

struct PinBadge: View {
    let number: Int
    var size: CGFloat = 23

    var body: some View {
        Text("\(number)").font(.system(size: size * 0.5, weight: .semibold)).monospacedDigit()
            .lineLimit(1).minimumScaleFactor(0.5).foregroundStyle(.white).padding(2)
            .frame(width: size, height: size).background(FoveoTheme.pin, in: Circle())
            .overlay(Circle().strokeBorder(.white, lineWidth: 1.25))
            .shadow(color: .black.opacity(0.12), radius: 1, y: 1)
    }
}

private struct PinSidebar: View {
    @ObservedObject var model: EditorModel
    let canvas: CanvasView
    @FocusState private var editing: UUID?

    var body: some View {
        let pins = model.markup.pins
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Pins & Notes").font(.callout.weight(.semibold))
                if !pins.isEmpty {
                    Text("\(pins.count)").font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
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
                    Text("Click the screenshot to place your first pin.")
                        .font(.callout.weight(.medium)).multilineTextAlignment(.center)
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if model.tool != .counter {
                        Button { model.startPinning() } label: {
                            HStack(spacing: 6) { Text("Pin Tool"); Keycap("P") }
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
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    canvas.commitText()
                    model.selectPin(pin.id)
                    canvas.window?.makeFirstResponder(canvas)
                } label: {
                    HStack(spacing: 8) {
                        PinBadge(number: pin.number, size: 22)
                        Text(locked ? "Saved into image" : "Pin \(pin.number)").font(.callout.weight(.medium))
                        Spacer()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(locked)
                if !locked {
                    Button {
                        canvas.commitText()
                        guard model.index(of: pin.id) != nil else { return }
                        model.selectPin(pin.id)
                        model.deleteSelection()
                        canvas.window?.makeFirstResponder(canvas)
                    } label: {
                        Image(systemName: "trash").font(.caption).foregroundStyle(.secondary).frame(width: 24, height: 24)
                    }
                    .buttonStyle(QuietButton()).help("Delete pin \(pin.number)").accessibilityLabel("Delete pin \(pin.number)")
                }
            }
            if locked { Text(pin.text).foregroundStyle(.secondary) }
            else {
                TextField("Add a note", text: Binding(
                    get: { model.index(of: pin.id).map { model.markup.items[$0].text } ?? "" },
                    set: { model.updateNote(pin.id, text: $0) }
                ), axis: .vertical)
                .textFieldStyle(.plain).lineLimit(1...8).focused($editing, equals: pin.id)
                .accessibilityLabel("Note for pin \(pin.number)")
                .onSubmit { canvas.window?.makeFirstResponder(canvas) }
            }
        }
        .padding(11).studioCard(radius: 10, fill: FoveoTheme.card)
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(model.selection == pin.id ? FoveoTheme.accent : .clear))
    }
}
