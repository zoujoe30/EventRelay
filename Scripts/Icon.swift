import AppKit
import Foundation

let output = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let n = base * scale
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.current = context
        let g = context.cgContext
        g.scaleBy(x: CGFloat(n) / 1024, y: CGFloat(n) / 1024)
        let tile = NSBezierPath(
            roundedRect: NSRect(x: 94, y: 94, width: 836, height: 836), xRadius: 195, yRadius: 195)
        g.saveGState()
        g.setShadow(
            offset: CGSize(width: 0, height: -18), blur: 32,
            color: NSColor.black.withAlphaComponent(0.21).cgColor)
        NSColor.systemBlue.setFill()
        tile.fill()
        g.restoreGState()
        NSGradient(colors: [
            NSColor(srgbRed: 0.06, green: 0.20, blue: 0.65, alpha: 1),
            NSColor(srgbRed: 0.13, green: 0.37, blue: 0.91, alpha: 1),
            NSColor(srgbRed: 0.23, green: 0.66, blue: 1, alpha: 1),
        ])!.draw(in: tile, angle: 57)
        let line = NSBezierPath()
        line.move(to: NSPoint(x: 235, y: 484))
        for (x, y) in [(359, 484), (453, 706), (571, 317), (668, 549), (778, 549)] {
            line.line(to: NSPoint(x: x, y: y))
        }
        line.lineCapStyle = .round
        line.lineJoinStyle = .round
        line.lineWidth = 64
        g.saveGState()
        g.setShadow(
            offset: CGSize(width: 0, height: -12), blur: 16,
            color: NSColor.systemIndigo.withAlphaComponent(0.5).cgColor)
        NSColor.white.setStroke()
        line.stroke()
        g.restoreGState()
        NSColor(srgbRed: 0.4, green: 1, blue: 0.85, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: 715, y: 485, width: 128, height: 128)).fill()
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(base)x\(base)" + (scale == 2 ? "@2x" : "") + ".png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name))
    }
}
