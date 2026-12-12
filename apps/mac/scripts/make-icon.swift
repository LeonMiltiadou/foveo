import AppKit

// Render the same vector mark as Chrome, with the inset used by macOS Dock icons.
let mark = try String(contentsOfFile: "../../packages/extension/public/icons/foveo.svg", encoding: .utf8)
func render(_ svg: String, size: Int, inset: CGFloat, path: String) throws {
    let image = NSImage(data: Data(svg.utf8))!
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let bounds = CGRect(x: 0, y: 0, width: size, height: size)
    image.draw(in: bounds.insetBy(dx: inset, dy: inset))
    NSGraphicsContext.restoreGraphicsState()
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

try render(mark, size: 1024, inset: 100, path: CommandLine.arguments[1])
let template = mark.replacingOccurrences(of: "<rect[^>]+/>", with: "", options: .regularExpression)
    .replacingOccurrences(of: "#38bdf8", with: "#000000").replacingOccurrences(of: "#f8fafc", with: "#000000")
try render(template, size: 36, inset: 0, path: "Resources/MenuBarTemplate@2x.png")
try render(template, size: 18, inset: 0, path: "Resources/MenuBarTemplate.png")
