import AppKit

// 生成应用图标（AppIcon.icns）。用法：swift tools/make_icon.swift <输出目录>
// 设计：粉色→紫色渐变圆角方块 + 白色音符与歌词行。

func render(pixels: Int) -> Data? {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    ctx.cgContext.setShouldAntialias(true)
    ctx.cgContext.setShouldSmoothFonts(true)
    let s = CGFloat(pixels) / 1024.0
    ctx.cgContext.scaleBy(x: s, y: s)

    // 背景
    let bg = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186)
    NSColor.clear.setFill()
    NSBezierPath(rect: NSRect(x: 0, y: 0, width: 1024, height: 1024)).fill()
    let gradient = NSGradient(colors: [
        NSColor(srgbRed: 1.00, green: 0.52, blue: 0.66, alpha: 1),
        NSColor(srgbRed: 0.93, green: 0.35, blue: 0.62, alpha: 1),
        NSColor(srgbRed: 0.56, green: 0.38, blue: 1.00, alpha: 1),
    ])!
    gradient.draw(in: bg, angle: -55)
    // 顶部高光
    NSGraphicsContext.saveGraphicsState()
    bg.addClip()
    let highlight = NSGradient(colorsAndLocations: (NSColor.white.withAlphaComponent(0.22), 0.0), (NSColor.white.withAlphaComponent(0.0), 0.55))!
    highlight.draw(in: NSRect(x: 100, y: 512, width: 824, height: 412), angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // 歌词行
    for (x, w, alpha) in [(262.0, 500.0, 0.92), (262.0, 360.0, 0.72)] {
        NSColor.white.withAlphaComponent(alpha).setFill()
        NSBezierPath(roundedRect: NSRect(x: x, y: 232, width: w, height: 46), xRadius: 23, yRadius: 23).fill()
    }
    // 音符
    let note = "♫" as NSString
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 470, weight: .bold),
        .foregroundColor: NSColor.white,
    ]
    let size = note.size(withAttributes: attrs)
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
    shadow.shadowBlurRadius = 18
    shadow.shadowOffset = NSSize(width: 0, height: -10)
    var noteAttrs = attrs
    noteAttrs[.shadow] = shadow
    note.draw(at: NSPoint(x: 512 - size.width / 2, y: 330), withAttributes: noteAttrs)

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = base * scale
        if let data = render(pixels: pixels) {
            let name = "icon_\(base)x\(base)\(scale == 2 ? "@2x" : "").png"
            try? data.write(to: URL(fileURLWithPath: outDir).appendingPathComponent(name))
        }
    }
}
print("icons written to \(outDir)")
