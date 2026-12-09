import AppKit

/// "字幕颜色" 菜单：预设配色 + 分别调"已唱 / 未唱 / 描边"三种颜色（打开系统调色盘，拖动时桌面字幕即时变色）。
final class ColorMenuController: NSObject, NSWindowDelegate {
    private let settings: AppSettings
    private let onChange: () -> Void
    private var picking: Part = .highlight
    private var opened = false

    private enum Part: Int {
        case highlight, text, stroke

        var title: String {
            switch self {
            case .highlight: return "已播放部分（高亮）的颜色…"
            case .text: return "未播放部分的颜色…"
            case .stroke: return "描边的颜色…"
            }
        }

        var current: String {
            let c = AppSettings.shared.lyricColors
            switch self {
            case .highlight: return c.highlight
            case .text: return c.text
            case .stroke: return c.stroke
            }
        }
    }

    init(settings: AppSettings, onChange: @escaping () -> Void) {
        self.settings = settings
        self.onChange = onChange
        super.init()
    }

    private func swatch(_ hex: String) -> NSImage {
        let size: CGFloat = 13
        let image = NSImage(size: NSSize(width: size + 4, height: size + 4), flipped: false) { _ in
            let path = NSBezierPath(ovalIn: NSRect(x: 2, y: 2, width: size, height: size))
            (NSColor(hex: hex) ?? .white).setFill()
            path.fill()
            NSColor.black.withAlphaComponent(0.4).setStroke()
            path.lineWidth = 1
            path.stroke()
            return true
        }
        image.isTemplate = false
        return image
    }

    func menu() -> NSMenu {
        let menu = NSMenu(title: "字幕颜色")
        let current = settings.lyricColors
        for preset in LyricColors.presets {
            let item = menu.addItem(withTitle: preset.name, action: #selector(applyPreset(_:)), keyEquivalent: "")
            item.target = self
            item.image = swatch(preset.colors.highlight)
            item.representedObject = preset.colors
            item.state = preset.colors == current ? .on : .off
        }
        menu.addItem(.separator())
        for part in [Part.highlight, .text, .stroke] {
            let item = menu.addItem(withTitle: part.title, action: #selector(pick(_:)), keyEquivalent: "")
            item.target = self
            item.image = swatch(part.current)
            item.tag = part.rawValue
        }
        menu.addItem(.separator())
        let reset = menu.addItem(withTitle: "恢复默认配色", action: #selector(resetColors), keyEquivalent: "")
        reset.target = self
        return menu
    }

    @objc private func applyPreset(_ sender: NSMenuItem) {
        guard let colors = sender.representedObject as? LyricColors else { return }
        settings.lyricColors = colors
        onChange()
    }

    @objc private func resetColors() {
        settings.lyricColors = .default
        onChange()
    }

    @objc private func pick(_ sender: NSMenuItem) {
        guard let part = Part(rawValue: sender.tag) else { return }
        picking = part
        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        panel.setTarget(self)
        panel.setAction(#selector(colorChanged(_:)))
        panel.delegate = self
        panel.color = NSColor(hex: part.current) ?? .white
        AppDelegate.activateApp()
        opened = true
        panel.orderFront(nil)
        panel.makeKey()
    }

    @objc private func colorChanged(_ panel: NSColorPanel) {
        var colors = settings.lyricColors
        let hex = panel.color.hexString
        switch picking {
        case .highlight: colors.highlight = hex
        case .text: colors.text = hex
        case .stroke: colors.stroke = hex
        }
        settings.lyricColors = colors
        onChange()
    }

    func windowWillClose(_ notification: Notification) {
        guard opened else { return }
        opened = false
        onChange()
    }
}
