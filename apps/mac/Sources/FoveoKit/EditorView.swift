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
            .frame(height: 60)
            .background(FoveoTheme.panel)

            Divider()

            HStack(spacing: 0) {
                CanvasRepresentable(canvas: canvas)
                if model.showsPins {
                    Divider()
                    PinSidebar(model: model, canvas: canvas)
                        .frame(width: 248).background(FoveoTheme.panel)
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
            ToolsGroup(model: model, compact: toolsMenu)
            Button {
                canvas.commitText()
                model.showsPins.toggle()
                canvas.window?.makeFirstResponder(canvas)
            } label: {
                Image(systemName: "sidebar.right")
                    .foregroundStyle(model.showsPins ? FoveoTheme.cyan : Color.primary)
                    .frame(width: 26, height: 28).contentShape(Rectangle())
            }.help("Pins & Notes").accessibilityLabel("Toggle Pins & Notes")
            Divider().frame(height: 22)
            PaletteGroup(model: model, compact: compact)
            Divider().frame(height: 22)
            SizeGroup(model: model)

            Spacer(minLength: 8)

            Button { canvas.commitText(); model.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!model.canUndo).help("Undo (⌘Z)")
            Button { canvas.commitText(); model.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(!model.canRedo).help("Redo (⇧⌘Z)")

            Menu {
                Button("Save Edits Into Image", action: flatten)
                    .disabled(!model.markup.hasEditableMarks)
                Divider()
                Button("Remove All Annotations") { canvas.commitText(); model.clearAll() }
                    .disabled(model.markup.items.isEmpty)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .fixedSize()

            if !inline {
                ConnectPill(activity: activity, compact: toolsMenu).frame(maxWidth: toolsMenu ? 22 : 152)
            }
            Button(action: copy) {
                if toolsMenu && !inline { Image(systemName: "doc.on.doc") } else { Text("Copy  ⌘C") }
            }
            .buttonStyle(StudioButton(small: true))
            .help("Copy with annotations and close (⌘C)")
            SendToAI(shots: [model.shot], placement: .editor, showing: $model.sending)
            if !inline {
                Button("Done", action: done)
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("Keep edits and close (Return)")
            }
        }
        .buttonStyle(.plain).padding(.horizontal, compact ? 8 : 14)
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
                        .frame(width: tool == .counter ? 58 : 31, height: 30)
                        .foregroundStyle(model.tool == tool ? FoveoTheme.canvas : Color.primary)
                        .background(RoundedRectangle(cornerRadius: 6).fill(model.tool == tool ? FoveoTheme.cyan : Color.clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tool.title)
                    .help("\(tool.title) (\(tool.key.uppercased()))")
                }
            }
            .padding(3)
            .studioCard(radius: 9, fill: FoveoTheme.card)
        }
    }
}

private struct Swatch: View {
    let color: RGBA
    let selected: Bool

    var body: some View {
        Circle()
            .fill(Color(nsColor: color.ns))
            .frame(width: 17, height: 17)
            .overlay(Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 1))
            .padding(2.5)
            .overlay(Circle().strokeBorder(selected ? FoveoTheme.cyan : .clear, lineWidth: 2))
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
                        .background(RoundedRectangle(cornerRadius: 6).fill(model.strokeSize == size ? Color.primary.opacity(0.14) : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(size.title) (\(size.key))")
            }
        }
    }
}

private struct PinSidebar: View {
    @ObservedObject var model: EditorModel
    let canvas: CanvasView
    @FocusState private var editing: UUID?

    var body: some View {
        let pins = model.markup.pins
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Pins & Notes").font(.headline)
                Text("\(pins.count)").monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button { model.showsPins = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("Hide notes").accessibilityLabel("Hide notes")
            }.padding(16)
            Divider()
            if pins.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "1.circle.fill").font(.system(size: 36)).foregroundStyle(FoveoTheme.cyan)
                    Text("Click anywhere on the screenshot to drop Pin #1 for your AI")
                        .font(.headline).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    if model.tool != .counter {
                        Button("Choose Pin  P") { model.startPinning() }.buttonStyle(StudioButton(small: true))
                    }
                }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(spacing: 10) {
                            ForEach(pins) { pin in row(pin).id(pin.id) }
                        }.padding(12)
                    }.onChange(of: model.selection) {
                        if let id = model.selection { reader.scrollTo(id) }
                    }
                }
            }
            Divider()
            HStack { Keycap("P"); Text("Add a pin").foregroundStyle(.secondary) }.padding(14)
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
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button {
                    canvas.commitText()
                    model.selectPin(pin.id)
                    canvas.window?.makeFirstResponder(canvas)
                } label: {
                    HStack {
                        Text("\(pin.number)").font(.headline.monospacedDigit()).foregroundStyle(FoveoTheme.canvas)
                            .frame(width: 23, height: 23).background(FoveoTheme.cyan, in: Circle())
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
                    } label: { Image(systemName: "trash").foregroundStyle(.secondary) }
                        .buttonStyle(.plain).help("Delete pin \(pin.number)").accessibilityLabel("Delete pin \(pin.number)")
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
        .padding(12).studioCard(fill: FoveoTheme.card)
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(model.selection == pin.id ? FoveoTheme.cyan : .clear))
    }
}
