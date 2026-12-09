import AppKit

/// 桌面悬浮歌词面板：无边框、透明、永远在最前、不抢焦点。
final class LyricsPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovableByWindowBackground = true
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = false
        identifier = NSUserInterfaceItemIdentifier("BiliLyricsPanel")
    }

    static func size(for preset: FontPreset) -> NSSize {
        let s = preset.size
        return NSSize(width: 900 + (s - 28) * 10, height: s * 3.1 + 20)
    }
}

/// 实际绘制歌词的视图。
final class LyricsView: NSView {
    var currentText = "" { didSet { if oldValue != currentText { beginTransition(from: oldValue) }; needsDisplay = true } }
    var nextText = "" { didSet { needsDisplay = true } }
    var translationText = "" { didSet { needsDisplay = true } }
    /// 当前行已唱部分的 UTF-16 长度（用于逐字高亮），-1 表示按比例估算
    var sungUnits = -1 { didSet { needsDisplay = true } }
    var sungFraction: CGFloat = 0 { didSet { needsDisplay = true } }
    var dimmed = false { didSet { needsDisplay = true } }
    var idle = false { didSet { needsDisplay = true } }
    var fontPreset: FontPreset = .medium { didSet { needsDisplay = true } }
    var showTranslation = true { didSet { needsDisplay = true } }

    var onDoubleClick: (() -> Void)?
    var contextMenuProvider: (() -> NSMenu?)?

    /// 配色：未唱的字 / 已唱的字（高亮）/ 描边
    var colors: (text: NSColor, highlight: NSColor, stroke: NSColor) = (
        NSColor(hex: LyricColors.default.text) ?? .white,
        NSColor(hex: LyricColors.default.highlight) ?? .yellow,
        NSColor(hex: LyricColors.default.stroke) ?? .black,
    ) { didSet { needsDisplay = true } }

    private var previousText: String?
    private var transitionStart: TimeInterval = 0
    private var transitionTimer: Timer?
    private let transitionDuration: TimeInterval = 0.32

    override var mouseDownCanMoveWindow: Bool { true }
    override var isOpaque: Bool { false }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuProvider?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 面板不抢键盘焦点
        window?.makeFirstResponder(nil)
    }

    private func beginTransition(from old: String) {
        guard !old.isEmpty, !currentText.isEmpty else { previousText = nil; return }
        previousText = old
        transitionStart = Date().timeIntervalSinceReferenceDate
        transitionTimer?.invalidate()
        transitionTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 40.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let p = (Date().timeIntervalSinceReferenceDate - self.transitionStart) / self.transitionDuration
            if p >= 1 {
                self.previousText = nil
                timer.invalidate()
            }
            self.needsDisplay = true
        }
    }

    override var frame: NSRect {
        didSet { if oldValue.size != frame.size { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        let size = fontPreset.size
        let baseAlpha: CGFloat = dimmed ? 0.45 : 1
        let width = bounds.width
        let now = Date().timeIntervalSinceReferenceDate
        let p = min(1, max(0, CGFloat((now - transitionStart) / transitionDuration)))

        let nextFont = size * 0.58
        let transFont = size * 0.5
        let curFont = idle ? size * 0.72 : size
        let nextH: CGFloat = nextText.isEmpty ? 0 : nextFont * 1.55
        let hasTrans = !idle && showTranslation && !translationText.isEmpty
        let transH: CGFloat = hasTrans ? transFont * 1.55 : 0
        let gap: CGFloat = 4

        var y: CGFloat = 6
        if nextH > 0 {
            drawLine(nextText, size: nextFont, weight: .medium, stroke: 2.2,
                     rect: NSRect(x: 0, y: y, width: width, height: nextH), alpha: baseAlpha * 0.6, sungUnits: 0)
            y += nextH + gap
        }
        if hasTrans {
            drawLine(translationText, size: transFont, weight: .regular, stroke: 2,
                     rect: NSRect(x: 0, y: y, width: width, height: transH), alpha: baseAlpha * 0.85, sungUnits: 0)
        }
        let curH = curFont * 1.5
        let curY = bounds.height - curH - 8
        if let old = previousText, p < 1 {
            drawLine(old, size: curFont, weight: .semibold, stroke: 4.0,
                     rect: NSRect(x: 0, y: curY + 10 * p, width: width, height: curH),
                     alpha: baseAlpha * (1 - p), sungUnits: 0)
        }
        var units = sungUnits
        if units < 0 {
            let total = currentText.utf16.count
            units = Int(CGFloat(total) * min(1, max(0, sungFraction)))
        }
        let offset: CGFloat = previousText == nil ? 0 : -10 * (1 - p)
        drawLine(currentText, size: curFont, weight: idle ? .medium : .semibold, stroke: 4.0,
                 rect: NSRect(x: 0, y: curY + offset, width: width, height: curH),
                 alpha: baseAlpha * (previousText == nil ? 1 : p), sungUnits: idle ? 0 : units)
    }

    private func attributes(size: CGFloat, weight: NSFont.Weight, alpha: CGFloat, stroke: CGFloat) -> [NSAttributedString.Key: Any] {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.5 * alpha)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: 1)
        return [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: colors.text.withAlphaComponent(alpha),
            .strokeColor: colors.stroke.withAlphaComponent(0.9 * alpha),
            .strokeWidth: -stroke,
            .shadow: shadow,
        ]
    }

    /// 在 rect 内水平垂直居中绘制一行文字；过宽时自动缩小字号，再过宽则尾部省略。
    private func drawLine(_ text: String, size: CGFloat, weight: NSFont.Weight, stroke: CGFloat,
                          rect: NSRect, alpha: CGFloat, sungUnits: Int) {
        guard !text.isEmpty, alpha > 0.01 else { return }
        let maxWidth = rect.width - 40
        let minHeight: CGFloat = max(12, size * 0.6)
        var fontSize = size
        var attributed = NSAttributedString(string: text, attributes: attributes(size: fontSize, weight: weight, alpha: alpha, stroke: stroke))
        var width = attributed.size().width
        while width > maxWidth, fontSize > minHeight {
            fontSize -= 1
            attributed = NSAttributedString(string: text, attributes: attributes(size: fontSize, weight: weight, alpha: alpha, stroke: stroke))
            width = attributed.size().width
        }
        if sungUnits > 0, sungUnits < attributed.length {
            let m = NSMutableAttributedString(attributedString: attributed)
            m.addAttribute(.foregroundColor, value: colors.highlight.withAlphaComponent(alpha),
                           range: NSRange(location: 0, length: sungUnits))
            attributed = m
        }
        var height = attributed.size().height
        if width > maxWidth {
            // 仍然太宽：单行尾部省略
            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byTruncatingTail
            let m = NSMutableAttributedString(attributedString: attributed)
            m.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: m.length))
            attributed = m
            let clip = NSRect(x: rect.minX + 20, y: rect.minY, width: maxWidth, height: rect.height)
            attributed.draw(with: clip, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            return
        }
        height = min(height, rect.height)
        let origin = NSPoint(x: rect.midX - width / 2, y: rect.midY - height / 2)
        attributed.draw(at: origin)
    }

    // MARK: 测试辅助

    /// 把当前视图渲染成 PNG（用于自动化截图验证）。background 回调负责先画背景（如模拟壁纸）。
    func renderPNG(background: ((NSRect) -> Void)? = nil) -> Data? {
        let scale: CGFloat = 2
        let w = Int(bounds.width * scale), h = Int(bounds.height * scale)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.cgContext.scaleBy(x: scale, y: scale)
        if let background {
            background(bounds)
        } else {
            NSColor(white: 0.93, alpha: 1).setFill()
            bounds.fill()
        }
        displayIgnoringOpacity(bounds, in: ctx)
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }
}
