import AppKit
import Vision

/// 自动化测试钩子：通过命令行参数控制应用（打开页面、自动播放、跳转、隐藏窗口、手动搜索等），
/// 并把运行状态写成 JSON 报告、把歌词面板渲染成 PNG，供无人值守测试使用。
final class TestHooks {
    struct Options {
        var openURL: URL?
        var volume: Double = 0.05
        var autoplay = false
        var exitAfter: Double = 0
        var reportPath: String?
        var pngPath: String?
        var showBrowser = true
        var seek: Double?
        var pngInterval: Double = 3
        var maxPng = 4
        var hideAfter: Double = 0
        var closeAfter: Double = 0
        var searchTest = false
        var uiTest = false
        var ocrTest = false
        var autoLaunchTest = false
        var colorTest = false
        var seekAny = false
        var activateForFrames = false
        var frameDir: String?
        var directTest = false
        var relaunchTest = false
    }

    static func isRequested(_ args: [String]) -> Bool { args.contains("--uitest") }

    let options: Options
    private unowned let app: AppDelegate
    private var timer: Timer?
    private var elapsed: Double = 0
    private var autoplayAttempts = 0
    private var seekAttempts = 0
    private var pngCount = 0
    private var lastPngAt = -999.0
    private var finished = false
    private var events: [String] = []
    private var diagnostics = ""
    private var uiResults: [String: String] = [:]
    private var searchResultsCount = -1
    private var ocrTargets: [Double] = []
    private var pageChecks: [[String: Any]] = []
    private var ocrSamples: [[String: Any]] = []
    private var ocrBusy = false
    private var resetAt: Double = 0
    private var textLog: [[String: Any]] = []
    private var lastLoggedText = ""
    private var lastLoggedPending = ""
    private var loggedStart: Double = 0

    init(arguments: [String], app: AppDelegate) {
        var o = Options()
        let args = arguments
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        o.openURL = value("--open").flatMap { URL(string: $0) }
        if let v = value("--volume").flatMap(Double.init) { o.volume = v }
        o.autoplay = args.contains("--autoplay")
        o.exitAfter = value("--exit-after").flatMap(Double.init) ?? 0
        o.reportPath = value("--report")
        o.pngPath = value("--png")
        o.showBrowser = !args.contains("--no-show")
        o.seek = value("--seek").flatMap(Double.init)
        if let v = value("--png-interval").flatMap(Double.init) { o.pngInterval = v }
        if let v = value("--max-png").flatMap(Int.init) { o.maxPng = v }
        o.hideAfter = value("--hide-after").flatMap(Double.init) ?? 0
        o.closeAfter = value("--close-after").flatMap(Double.init) ?? 0
        o.searchTest = args.contains("--search-test")
        o.uiTest = args.contains("--ui-test")
        o.ocrTest = args.contains("--ocr-test")
        o.autoLaunchTest = args.contains("--autolaunch-test")
        o.colorTest = args.contains("--color-test")
        o.seekAny = args.contains("--seek-any")
        o.activateForFrames = args.contains("--activate-for-frames")
        o.directTest = args.contains("--direct-test")
        o.relaunchTest = args.contains("--relaunch-test")
        o.frameDir = value("--frames")
        options = o
        self.app = app
    }

    func start() {
        let browser = app.browserController
        browser.onNavigationFinished = { [weak self] url in self?.navigationFinished(url) }
        if options.showBrowser { browser.show() }
        if let url = options.openURL {
            browser.load(url)
        } else if let url = URL(string: "https://www.bilibili.com/") {
            browser.load(url)
        }
        // 菜单构建不崩溃
        let statusMenu = app.statusMenuForTest
        uiResults["statusMenuItems"] = String(statusMenu.items.count)
        uiResults["statusMenuTitles"] = statusMenu.items.map(\.title).joined(separator: " | ")
        uiResults["mainMenuItems"] = String(NSApp.mainMenu?.items.count ?? -1)
        // 「使用帮助」显示的应该是打包进来的完整说明，而不是内置的简短版
        uiResults["helpTextFirstLine"] = String(HelpText.content.split(separator: "\n").first ?? "")
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        writeReport()
    }

    private func navigationFinished(_ url: URL?) {
        events.append("navigation:\(url?.absoluteString ?? "")")
        if options.autoplay {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.attemptAutoplay() }
        }
    }

    private func attemptAutoplay() {
        autoplayAttempts += 1
        let vol = options.volume
        app.browserController.evaluate("window.__biliLyricsBridge ? window.__biliLyricsBridge.autoplay(\(vol)) : 'nobridge'") { [weak self] r in
            guard let self else { return }
            let e = "autoplay:\(r ?? "nil")"
            if self.events.last != e { self.events.append(e) }
        }
    }

    private func tick() {
        guard !finished else { return }
        elapsed += 1
        let state = lyrics.currentState
        if options.autoplay, autoplayAttempts < 60, state.noVideo || state.paused {
            attemptAutoplay()
        }
        // 测试用：跳到指定时间点（页面重新加载后进度归零时再跳一次，最多 6 次）
        if let seek = options.seek, seekAttempts < 6, !state.noVideo, state.duration > seek + 5, !state.paused,
           state.time < seek - 3 || (options.seekAny && seekAttempts < 2 && abs(state.time - seek) > 8) {
            seekAttempts += 1
            browser.evaluate("window.__biliLyricsBridge && window.__biliLyricsBridge.seek(\(seek))")
            events.append("seek:\(seek)@\(Int(state.time))")
            // 跳转后 OCR 采样点重新排
            ocrTargets = []
            ocrSamples = []
        }
        // 页面检查：确认没有被"浏览器版本过低"等页面拦截
        if elapsed == 6 || elapsed == 14 || elapsed == 28 || elapsed == 50 {
            browser.evaluate(PageSummary.script) { [weak self] r in
                guard let self, let text = r as? String, let data = text.data(using: .utf8),
                      var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
                let href = obj["href"] as? String ?? ""
                let title = obj["title"] as? String ?? ""
                let body = obj["body"] as? String ?? ""
                obj["elapsed"] = self.elapsed
                obj["blocked"] = title.contains("版本过低") || body.contains("版本过低")
                    || href.contains("blackboard/fe/activity-") || title.contains("出错啦")
                self.pageChecks.append(obj)
                self.writeReport()
            }
        }
        if elapsed == 4 || elapsed == 10 || elapsed == 20 || elapsed == 40 {
            browser.evaluate(PageDiagnostics.script) { [weak self] r in
                guard let self else { return }
                self.diagnostics = (r as? String) ?? String(describing: r ?? "nil")
                self.writeReport()
            }
        }
        // OCR 同步校验：播放时间到达目标点时截一帧
        if options.ocrTest {
            if ocrTargets.isEmpty, !state.noVideo, state.duration > 60 {
                let first = max(state.time + 6, 40)
                ocrTargets = stride(from: first, to: min(state.duration - 10, first + 240), by: 15).map { $0 }
            }
            if !ocrBusy, let target = ocrTargets.first, state.time >= target, !state.paused, state.duration > 0 {
                ocrTargets.removeFirst()
                ocrBusy = true
                // 窗口被别的窗口完全挡住时视频画面会停止绘制（截出来是黑的），截图前确保窗口在前
                if options.activateForFrames { browser.show(); AppDelegate.activateApp() }
                browser.evaluate(FrameCapture.script) { [weak self] r in self?.handleFrame(r) }
            }
        }
        runSteps()
        // 记录桌面字幕上出现的文字（变了才记一条）
        if lyrics.view.currentText != lastLoggedText || (lyrics.track?.pending ?? "") != lastLoggedPending {
            lastLoggedText = lyrics.view.currentText
            lastLoggedPending = lyrics.track?.pending ?? ""
            textLog.append(["elapsed": elapsed, "videoTime": state.currentTime(), "text": lyrics.view.currentText,
                            "next": lyrics.view.nextText, "pending": lyrics.track?.pending ?? "",
                            "source": lyrics.track?.lyric?.source ?? ""])
            if textLog.count > 600 { textLog.removeFirst() }
        }
        if elapsed.truncatingRemainder(dividingBy: 10) == 0, elapsed > 0 {
            events.append("t\(Int(elapsed)) track=\(state.trackKey) time=\(Int(state.time)) cur=\(lyrics.view.currentText.prefix(14)) next=\(lyrics.view.nextText.prefix(10)) vis=\(browser.isVisible)")
        }
        writeReport()
        if let path = options.pngPath, !app.lyrics.view.currentText.isEmpty,
           elapsed - lastPngAt >= options.pngInterval, pngCount < options.maxPng {
            lastPngAt = elapsed
            pngCount += 1
            let numbered = path.replacingOccurrences(of: ".png", with: ".\(pngCount).png")
            writePNG(numbered, dark: false)
            writePNG(path, dark: true)
        }
        if options.exitAfter > 0, elapsed >= options.exitAfter {
            finished = true
            writeReport()
            exit(0)
        }
    }

    /// 按时间点执行的操作序列。
    private var lyrics: LyricsCoordinator { app.lyrics }
    private var browser: BrowserWindowController { app.browserController }

    /// 在网页里问 B 站"你看到的我的地址是多少"，确认网页是不是真的换了线路
    private func probeExitIP(into key: String) {
        let js = "try { const r = await fetch('https://api.bilibili.com/x/web-interface/zone', { cache: 'no-store' }); const j = await r.json(); return j.data.addr + ' ' + j.data.country + ' ' + j.data.isp } catch (e) { return 'ERR ' + e.message }"
        app.browserController.webView.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let v): self.uiResults[key] = String(describing: v ?? "nil")
            case .failure(let e): self.uiResults[key] = "FAIL \(e.localizedDescription)"
            }
            self.writeReport()
        }
    }

    private func runSteps() {
        let t = Int(elapsed)
        if options.searchTest {
            if t == 14 { app.openSearchForTest(keyword: "赵雷 成都") }
            if t == 21 { app.pickSearchResultForTest(0) }
            if t == 28 {
                uiResults["searchResultsCount"] = String(searchResultsCount)
                uiResults["searchPickLyric"] = lyrics.track?.lyric?.title ?? "(无)"
                uiResults["searchPickSource"] = lyrics.track?.lyric?.source ?? ""
                lyrics.resetOverrideAndResolve()
                resetAt = elapsed
            }
            if resetAt > 0, t == Int(resetAt) + 10 {
                uiResults["afterResetLyric"] = lyrics.track?.lyric?.title ?? "(无)"
            }
        }
        if options.relaunchTest, t == 12 { app.relaunchForTest() }
        if options.directTest {
            // 直连开关：像在菜单里点「直连 B 站」一样打开 → 网页重新加载 → 再关掉 → 再加载
            if t == 6 {
                uiResults["directBeforeSetting"] = String(AppSettings.shared.directConnection)
                probeExitIP(into: "directBeforeIP")
            }
            if t == 9 { app.toggleDirectConnectionForTest() }
            if t == 11 {
                uiResults["directAfterSetting"] = String(AppSettings.shared.directConnection)
                uiResults["directAfterHTTPDirect"] = String(HTTP.shared.isDirect)
            }
            if [16, 24, 32, 40, 48].contains(t) {
                uiResults["directAfterRelayTunnels@\(t)"] = String(DirectRelay.shared.tunnelsOpened)
                probeExitIP(into: "directAfterIP@\(t)")
            }
            if t == 26 { uiResults["directAfterTitle"] = app.browserController.webView.title ?? "" }
            if t == 30 { app.toggleDirectConnectionForTest() }
            // 取消直连：设置和后台请求立即恢复，网页要重启软件才恢复（重启前继续走中转，页面不受影响）
            if t == 33 {
                uiResults["directOffSetting"] = String(AppSettings.shared.directConnection)
                uiResults["directOffHTTPDirect"] = String(HTTP.shared.isDirect)
            }
            if t == 50 {
                uiResults["directOffRelayStillRunning"] = String(DirectRelay.shared.port > 0)
                uiResults["directOffTitle"] = app.browserController.webView.title ?? ""
                probeExitIP(into: "directOffIP")
            }
        }
        if options.uiTest {
            if t == 30 {
                lyrics.adjustOffset(by: 0.5)
                lyrics.setLocked(true)
                AppSettings.shared.fontPreset = .large
                lyrics.refresh()
            }
            if t == 33 {
                uiResults["offsetAfterAdjust"] = String(lyrics.lyricOffset)
                uiResults["lockedApplied"] = String(lyrics.panel.ignoresMouseEvents)
                uiResults["panelSizeLarge"] = NSStringFromSize(lyrics.panel.frame.size)
                uiResults["panelVisibleLarge"] = String(lyrics.panel.isVisible)
            }
            if t == 36 {
                lyrics.resetOffset()
                lyrics.setLocked(false)
                AppSettings.shared.fontPreset = .medium
                lyrics.refresh()
                uiResults["panelSizeMedium"] = NSStringFromSize(lyrics.panel.frame.size)
                uiResults["offsetAfterReset"] = String(lyrics.lyricOffset)
                uiResults["unlockedApplied"] = String(!lyrics.panel.ignoresMouseEvents)
            }
            if t == 40 {
                AppSettings.shared.lyricsVisible = false
                lyrics.refresh()
                uiResults["hiddenWhenDisabled"] = String(!lyrics.panel.isVisible)
            }
            if t == 43 {
                AppSettings.shared.lyricsVisible = true
                lyrics.refresh()
                uiResults["visibleWhenEnabled"] = String(lyrics.panel.isVisible)
            }
        }
        if options.colorTest {
            // 配色：预设 → 自定义 → 恢复默认
            if t == 24 {
                AppSettings.shared.lyricColors = LyricColors.presets[1].colors
                lyrics.refresh()
            }
            if t == 27 {
                uiResults["colorPresetApplied"] = colorsDescription
                if let path = options.pngPath { writePNG(path.replacingOccurrences(of: ".png", with: ".preset.png"), dark: false) }
                AppSettings.shared.lyricColors = LyricColors(text: "#FF0000", highlight: "#00FF00", stroke: "#0000FF")
                lyrics.refresh()
            }
            if t == 30 {
                uiResults["colorCustomApplied"] = colorsDescription
                if let path = options.pngPath { writePNG(path.replacingOccurrences(of: ".png", with: ".custom.png"), dark: false) }
                app.openColorPickerForTest(part: 1)
                uiResults["colorPanelVisible"] = String(NSColorPanel.shared.isVisible)
                uiResults["colorPanelTargetOK"] = String(app.colorPickerTargetForTest)
            }
            if t == 33 {
                AppSettings.shared.lyricColors = .default
                lyrics.refresh()
            }
            if t == 34 { NSColorPanel.shared.close() }
            if t == 36 {
                uiResults["colorDefaultRestored"] = colorsDescription
                uiResults["colorPanelClosed"] = String(!NSColorPanel.shared.isVisible)
            }
        }
        if options.autoLaunchTest {
            if t == 6 {
                do {
                    try AppSettings.shared.setAutoLaunch(true, openSettings: false)
                    uiResults["autoLaunchEnabled"] = String(AppSettings.shared.autoLaunchEnabled)
                } catch {
                    uiResults["autoLaunchError"] = error.localizedDescription
                }
            }
            if t == 12 {
                do {
                    try AppSettings.shared.setAutoLaunch(false, openSettings: false)
                    uiResults["autoLaunchDisabled"] = String(!AppSettings.shared.autoLaunchEnabled)
                } catch {
                    uiResults["autoLaunchDisableError"] = error.localizedDescription
                }
            }
        }
        if options.hideAfter > 0, t == Int(options.hideAfter) {
            browser.hide()
            events.append("hide-browser")
        }
        if options.closeAfter > 0, t == Int(options.closeAfter) {
            browser.performCloseForTest()
            events.append("close-browser(visible=\(browser.isVisible))")
        }
    }

    private var colorsDescription: String {
        let c = AppSettings.shared.lyricColors
        let v = lyrics.view.colors
        return "settings=\(c.text)/\(c.highlight)/\(c.stroke) view=\(v.text.hexString)/\(v.highlight.hexString)/\(v.stroke.hexString)"
    }

    private func handleFrame(_ result: Any?) {
        defer { ocrBusy = false }
        guard let json = (result as? String).flatMap({ $0.data(using: .utf8) }).flatMap({ try? JSON(data: $0) }),
              let dataURL = json["data"].string, let comma = dataURL.range(of: "base64,"),
              let data = Data(base64Encoded: String(dataURL[comma.upperBound...])), data.count > 1000 else {
            events.append("frame-capture-failed")
            return
        }
        let t = json["t"].doubleValue
        if let dir = options.frameDir {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(String(format: "frame_%05.1f.jpg", t)))
        }
        let current = lyrics.view.currentText
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let text = FrameOCR.recognize(data)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.ocrSamples.append(["videoTime": t, "ocr": text, "lrcCurrent": current])
                self.events.append("ocr@\(Int(t))")
                self.writeReport()
            }
        }
    }

    func searchResultsArrived(_ count: Int) {
        searchResultsCount = count
        events.append("search-results:\(count)")
    }

    private func writeReport() {
        guard let path = options.reportPath else { return }
        var report = app.lyrics.snapshot()
        report["elapsed"] = elapsed
        report["autoplayAttempts"] = autoplayAttempts
        report["events"] = events
        report["ui"] = uiResults
        report["browserVisible"] = app.browserController.isVisible
        report["browserMiniaturized"] = app.browserController.window?.isMiniaturized ?? false
        report["browserURL"] = app.browserController.webView.url?.absoluteString ?? ""
        report["browserTitle"] = app.browserController.webView.title ?? ""
        report["pngCount"] = pngCount
        report["diagnostics"] = diagnostics
        report["ocrSamples"] = ocrSamples
        report["pageChecks"] = pageChecks
        report["textLog"] = textLog
        if let lyric = app.lyrics.track?.lyric {
            report["lyricTitle"] = lyric.title
            report["lyricArtist"] = lyric.artist
            report["lyricFirstLines"] = lyric.lines.prefix(5).map { String(format: "%.1f", $0.start) + " " + $0.text }
            report["lyricLastStart"] = lyric.lines.last?.start ?? 0
            report["lrcTimeline"] = lyric.lines.map { ["start": $0.start, "text": $0.text] }
        }
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    private func writePNG(_ path: String, dark: Bool) {
        let view = app.lyrics.view
        guard let data = view.renderPNG(background: { [weak self] rect in
            self?.drawBackground(dark: dark, rect: rect)
        }) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private func drawBackground(dark: Bool, rect: NSRect) {
        let gradient = NSGradient(
            starting: dark ? NSColor(white: 0.10, alpha: 1) : NSColor(srgbRed: 0.55, green: 0.75, blue: 0.95, alpha: 1),
            ending: dark ? NSColor(white: 0.40, alpha: 1) : NSColor(srgbRed: 0.90, green: 0.93, blue: 0.70, alpha: 1))
        gradient?.draw(in: rect, angle: -90)
        NSColor.white.withAlphaComponent(dark ? 0.10 : 0.45).setFill()
        NSBezierPath(ovalIn: NSRect(x: rect.width * 0.12, y: rect.height * 0.15, width: rect.height * 0.7,
                                    height: rect.height * 0.7)).fill()
        NSColor.black.withAlphaComponent(0.15).setFill()
        NSBezierPath(rect: NSRect(x: rect.width * 0.62, y: 0, width: rect.width * 0.2, height: rect.height)).fill()
    }
}

/// 用系统 Vision 框架做文字识别。
enum FrameOCR {
    static func recognize(_ data: Data) -> [String] {
        guard let image = NSImage(data: data), let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        do {
            try handler.perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        } catch {
            return ["ocr-error: \(error)"]
        }
    }
}
