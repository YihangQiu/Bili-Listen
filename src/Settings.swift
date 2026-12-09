import AppKit
import ServiceManagement

enum FontPreset: String, CaseIterable {
    case small = "小"
    case medium = "中"
    case large = "大"
    case extraLarge = "特大"

    var size: CGFloat {
        switch self {
        case .small: return 22
        case .medium: return 28
        case .large: return 34
        case .extraLarge: return 42
        }
    }

    static let defaultPreset = FontPreset.medium
}

/// 歌词配色（#RRGGBB）。
struct LyricColors: Equatable {
    /// 还没唱到的字
    var text: String
    /// 已经唱到的字（高亮）
    var highlight: String
    /// 描边
    var stroke: String

    static let `default` = LyricColors(text: "#FFFFFF", highlight: "#FFCC40", stroke: "#000000")

    static let presets: [(name: String, colors: LyricColors)] = [
        ("经典（白字 · 黄色高亮）", .default),
        ("樱花粉", LyricColors(text: "#FFFFFF", highlight: "#FF7EB6", stroke: "#000000")),
        ("天空蓝", LyricColors(text: "#FFFFFF", highlight: "#55D6FF", stroke: "#000000")),
        ("薄荷绿", LyricColors(text: "#FFFFFF", highlight: "#5EE6A8", stroke: "#000000")),
        ("活力橙", LyricColors(text: "#FFFFFF", highlight: "#FF8A3D", stroke: "#000000")),
        ("葡萄紫", LyricColors(text: "#FFFFFF", highlight: "#C08BFF", stroke: "#000000")),
        ("热情红", LyricColors(text: "#FFFFFF", highlight: "#FF6B6B", stroke: "#000000")),
        ("黑字白边（浅色壁纸用）", LyricColors(text: "#1A1A1A", highlight: "#E0352B", stroke: "#FFFFFF")),
    ]

    var isPreset: Bool { LyricColors.presets.contains { $0.colors == self } }
}

extension NSColor {
    /// 从 "#RRGGBB" 创建颜色；格式不对返回 nil。
    convenience init?(hex: String) {
        var h = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if h.hasPrefix("#") { h.removeFirst() }
        guard h.count == 6, let value = UInt32(h, radix: 16) else { return nil }
        self.init(srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
                  green: CGFloat((value >> 8) & 0xFF) / 255,
                  blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    /// "#RRGGBB" 形式（统一转到 sRGB）。
    var hexString: String {
        let c = usingColorSpace(.sRGB) ?? self
        return String(format: "#%02X%02X%02X", Int((c.redComponent * 255).rounded()),
                      Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
    }
}

/// 所有持久化设置（窗口位置、字号、偏移等）。
final class AppSettings {
    static let shared = AppSettings()
    private let d = UserDefaults.standard

    init() {
        d.register(defaults: [
            "fontPreset": FontPreset.defaultPreset.rawValue,
            "bilingual": true,
            "lyricsVisible": true,
            "locked": false,
            "toSimplified": true,
            "colorText": LyricColors.default.text,
            "colorHighlight": LyricColors.default.highlight,
            "colorStroke": LyricColors.default.stroke,
        ])
    }

    private func save() { d.synchronize() }

    var fontPreset: FontPreset {
        get { FontPreset(rawValue: d.string(forKey: "fontPreset") ?? "") ?? .defaultPreset }
        set { d.set(newValue.rawValue, forKey: "fontPreset"); save() }
    }

    var bilingual: Bool {
        get { d.bool(forKey: "bilingual") }
        set { d.set(newValue, forKey: "bilingual"); save() }
    }

    var lyricsVisible: Bool {
        get { d.bool(forKey: "lyricsVisible") }
        set { d.set(newValue, forKey: "lyricsVisible"); save() }
    }

    /// 繁体歌词自动转为简体
    var toSimplified: Bool {
        get { d.bool(forKey: "toSimplified") }
        set { d.set(newValue, forKey: "toSimplified"); save() }
    }

    var locked: Bool {
        get { d.bool(forKey: "locked") }
        set { d.set(newValue, forKey: "locked"); save() }
    }

    /// 直连（不使用系统代理）。开着代理软件时 B 站经常被拦截（网页显示"出错啦"）。
    /// 调试时可以用环境变量 BL_DIRECT=1 强制打开（不写入设置）。
    var directConnection: Bool {
        get { d.bool(forKey: "directConnection") || ProcessInfo.processInfo.environment["BL_DIRECT"] == "1" }
        set { d.set(newValue, forKey: "directConnection"); save() }
    }

    /// 歌词颜色
    var lyricColors: LyricColors {
        get {
            LyricColors(text: d.string(forKey: "colorText") ?? LyricColors.default.text,
                        highlight: d.string(forKey: "colorHighlight") ?? LyricColors.default.highlight,
                        stroke: d.string(forKey: "colorStroke") ?? LyricColors.default.stroke)
        }
        set {
            d.set(newValue.text, forKey: "colorText")
            d.set(newValue.highlight, forKey: "colorHighlight")
            d.set(newValue.stroke, forKey: "colorStroke")
            save()
        }
    }

    /// 供绘制使用的颜色对象
    var resolvedColors: (text: NSColor, highlight: NSColor, stroke: NSColor) {
        let c = lyricColors
        return (NSColor(hex: c.text) ?? .white,
                NSColor(hex: c.highlight) ?? NSColor(srgbRed: 1, green: 0.8, blue: 0.25, alpha: 1),
                NSColor(hex: c.stroke) ?? .black)
    }

    var panelOrigin: CGPoint? {
        get {
            guard let s = d.string(forKey: "panelOrigin") else { return nil }
            let parts = s.split(separator: ",").compactMap { Double($0) }
            guard parts.count == 2 else { return nil }
            return CGPoint(x: parts[0], y: parts[1])
        }
        set {
            if let p = newValue { d.set("\(Int(p.x)),\(Int(p.y))", forKey: "panelOrigin") } else { d.removeObject(forKey: "panelOrigin") }
        }
    }

    var browserFrame: NSRect? {
        get {
            guard let s = d.string(forKey: "browserFrame") else { return nil }
            let parts = s.split(separator: ",").compactMap { Double($0) }
            guard parts.count == 4 else { return nil }
            return NSRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
        }
        set {
            if let r = newValue {
                d.set("\(Int(r.origin.x)),\(Int(r.origin.y)),\(Int(r.width)),\(Int(r.height))", forKey: "browserFrame")
            } else {
                d.removeObject(forKey: "browserFrame")
            }
        }
    }

    /// 重启软件后要回到的页面（只用一次，用完就清掉）
    var lastURL: String? {
        get { d.string(forKey: "lastURL") }
        set { d.set(newValue, forKey: "lastURL") }
    }

    var welcomed: Bool {
        get { d.bool(forKey: "welcomed") }
        set { d.set(newValue, forKey: "welcomed"); save() }
    }

    var startPage: String {
        d.string(forKey: "startPage") ?? "https://www.bilibili.com/"
    }

    // MARK: 开机自启动（macOS 13+）

    var autoLaunchEnabled: Bool {
        get { SMAppService.mainApp.status == .enabled }
    }

    enum AutoLaunchError: LocalizedError {
        case unsupported, failed(Error), requiresApproval
        var errorDescription: String? {
            switch self {
            case .unsupported: return "当前系统版本不支持开机自启动设置"
            case .failed(let e): return "设置失败：\(e.localizedDescription)"
            case .requiresApproval: return "需要在「系统设置 → 通用 → 登录项」中允许"
            }
        }
    }

    func setAutoLaunch(_ on: Bool, openSettings: Bool = true) throws {
        if #available(macOS 13.0, *) {
            do {
                if on {
                    try SMAppService.mainApp.register()
                    if SMAppService.mainApp.status == .requiresApproval {
                        if openSettings { SMAppService.openSystemSettingsLoginItems() }
                        throw AutoLaunchError.requiresApproval
                    }
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch let e as AutoLaunchError {
                throw e
            } catch {
                throw AutoLaunchError.failed(error)
            }
        } else {
            throw AutoLaunchError.unsupported
        }
    }
}
