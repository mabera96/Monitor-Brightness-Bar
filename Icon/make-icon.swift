// Draws the BrightnessBar app icon and writes AppIcon.icns. Run: swift make-icon.swift
import AppKit

func render(size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = size / 1024

    // macOS icon grid: 824pt rounded square centered on a 1024 canvas.
    let tile = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let tilePath = NSBezierPath(roundedRect: tile, xRadius: 185 * s, yRadius: 185 * s)
    NSGraphicsContext.current?.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    shadow.shadowOffset = NSSize(width: 0, height: -10 * s)
    shadow.shadowBlurRadius = 24 * s
    shadow.set()
    NSColor.black.setFill()
    tilePath.fill()
    NSGraphicsContext.current?.restoreGraphicsState()

    NSGradient(colors: [NSColor(srgbRed: 0.11, green: 0.13, blue: 0.30, alpha: 1),
                        NSColor(srgbRed: 0.27, green: 0.33, blue: 0.78, alpha: 1)])!
        .draw(in: tilePath, angle: 90)

    let center = NSPoint(x: 512 * s, y: 512 * s)

    // Rays.
    NSColor.white.withAlphaComponent(0.85).setStroke()
    for i in 0..<12 {
        let a = CGFloat(i) * .pi / 6
        let ray = NSBezierPath()
        ray.lineWidth = 34 * s
        ray.lineCapStyle = .round
        ray.move(to: NSPoint(x: center.x + cos(a) * 262 * s, y: center.y + sin(a) * 262 * s))
        ray.line(to: NSPoint(x: center.x + cos(a) * 322 * s, y: center.y + sin(a) * 322 * s))
        ray.stroke()
    }

    // Half-filled disc: bright left half, outlined right half.
    let r = 190 * s
    let disc = NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r))
    NSColor.white.withAlphaComponent(0.12).setFill()
    disc.fill()
    let left = NSBezierPath()
    left.move(to: NSPoint(x: center.x, y: center.y + r))
    left.appendArc(withCenter: center, radius: r, startAngle: 90, endAngle: 270, clockwise: false)
    left.close()
    NSColor(srgbRed: 1.0, green: 0.93, blue: 0.70, alpha: 1).setFill()
    left.fill()
    disc.lineWidth = 30 * s
    NSColor.white.setStroke()
    disc.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let fm = FileManager.default
let iconset = "AppIcon.iconset"
try? fm.removeItem(atPath: iconset)
try! fm.createDirectory(atPath: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        let png = render(size: CGFloat(base * scale)).representation(using: .png, properties: [:])!
        try! png.write(to: URL(fileURLWithPath: "\(iconset)/\(name)"))
    }
}
try! render(size: 1024).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "AppIcon.png"))
