import AppKit

// Native iconset using the two unequal panes of the design document's mark.
let directory = URL(fileURLWithPath: CommandLine.arguments[1])
for pt in [16, 32, 128, 256, 512] {
    for factor in [1, 2] {
        let px = pt * factor
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
        let base = NSBezierPath(
            roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.24)
        shadow.shadowOffset = NSSize(width: 0, height: -16)
        shadow.shadowBlurRadius = CGFloat(px) * 0.025
        NSGraphicsContext.saveGraphicsState()
        shadow.set()
        NSColor.white.setFill()
        base.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGradient(starting: NSColor(srgbRed: 0.85, green: 0.94, blue: 0.97, alpha: 1), ending: .white)!.draw(
            in: base, angle: 90)
        func pane(_ x: CGFloat, _ height: CGFloat, _ low: NSColor, _ high: NSColor) {
            let path = NSBezierPath(
                roundedRect: NSRect(x: x, y: 244, width: 261, height: height), xRadius: 52, yRadius: 52)
            NSGradient(starting: low, ending: high)!.draw(in: path, angle: 90)
        }
        pane(
            228, 540, NSColor(srgbRed: 0, green: 0.32, blue: 0.38, alpha: 1),
            NSColor(srgbRed: 0, green: 0.54, blue: 0.56, alpha: 1))
        pane(
            535, 434, NSColor(srgbRed: 0.11, green: 0.6, blue: 0.58, alpha: 1),
            NSColor(srgbRed: 0.4, green: 0.8, blue: 0.72, alpha: 1))
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(pt)x\(pt)" + (factor == 2 ? "@2x" : "") + ".png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(name))
    }
}
