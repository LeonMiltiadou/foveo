import AppKit
import SwiftUI

/// The editor window's contents: the toolbar above the canvas.
struct EditorView: View {
    @ObservedObject var model: EditorModel
    let canvas: CanvasView
    let copy: () -> Void
    let flatten: () -> Void
    let done: () -> Void
    @State private var sending = false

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
            .frame(height: 50)
            .background(.bar)

            Divider()

            CanvasRepresentable(canvas: canvas)
        }
    }

    private func toolbar(compact: Bool, toolsMenu: Bool = false) -> some View {
        HStack(spacing: compact ? 6 : 10) {
            ToolsGroup(model: model, compact: toolsMenu)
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

            Button(action: copy) {
                if compact { Image(systemName: "doc.on.doc") } else { Label("Copy", systemImage: "doc.on.doc") }
            }
            .help("Copy with annotations and close (⌘C)")
            SendToAI(shots: [model.shot], placement: .editor, showing: $sending)
            Button("Done", action: done)
                .buttonStyle(.borderedProminent)
                .help("Keep edits and close (Return)")
        }
        .padding(.horizontal, compact ? 8 : 12)
        .fixedSize(horizontal: true, vertical: false)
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
                        Image(systemName: tool.symbol)
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: 28, height: 26)
                            .foregroundStyle(model.tool == tool ? Color.white : Color.primary)
                            .background(RoundedRectangle(cornerRadius: 6).fill(model.tool == tool ? Color.accentColor : Color.clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("\(tool.title) (\(tool.key.uppercased()))")
                }
            }
            .padding(3)
            .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.06)))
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
            .overlay(Circle().strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2))
    }
}

private struct PaletteGroup: View {
    @ObservedObject var model: EditorModel
    let compact: Bool
    @State private var open = false

    var body: some View {
        if compact {
            Button { open.toggle() } label: { Swatch(color: model.color, selected: true) }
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
