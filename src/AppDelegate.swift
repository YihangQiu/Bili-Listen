import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    private var browser: BrowserWindowController!
    private(set) var lyrics: LyricsCoordinator!
    private var searchWindow: SearchWindowController?
    private var helpWindow: NSWindow?
    private var statusItem: NSStatusItem!
    private var lyricsMainMenu: NSMenu?
    private let settings = AppSettings.shared
    private var activity: NSObjectProtocol?
    private var testHooks: TestHooks?
    private let arguments: [String]
    /// 本次启动是否已经问过"要不要下载语音识别模型"（最多问一次）
    private var modelOffered = false
    private lazy var colorMenu = ColorMenuController(settings: settings) { [weak self] in self?.lyrics.refresh() }

    init(arguments: [String]) {
        self.arguments = arguments
        super.init()
    }

    // MARK: - 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 不让系统把多个窗口合并成标签页（否则关闭搜索窗口会连播放窗口一起隐藏）
        NSWindow.allowsAutomaticWindowTabbing = false
        buildMainMenu()
        setupStatusItem()
        lyrics = LyricsCoordinator()
        browser = BrowserWindowController()
        browser.onState = { [weak self] state in self?.lyrics.apply(state) }
        lyrics.view.contextMenuProvider = { [weak self] in
            let menu = NSMenu()
            self?.addLyricsItems(to: menu, statusBar: false)
            return menu
        }
        lyrics.onTrackChanged = { [weak self] _ in self?.updateStatusTooltip() }
        lyrics.onModelMissing = { [weak self] in self?.offerModelDownload() }
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep],
                                                         reason: "保持音乐播放与桌面字幕同步")
        Task { await BiliSession.ensureCookies() }

        if TestHooks.isRequested(arguments) {
            let hooks = TestHooks(arguments: arguments, app: self)
            testHooks = hooks
            hooks.start()
        } else {
            browser.show()
            // 重启软件后回到重启前的页面（lastURL 只用一次）
            if let s = settings.lastURL, let url = URL(string: s), let scheme = url.scheme, scheme == "https" {
                settings.lastURL = nil
                browser.load(url)
            } else if let url = URL(string: settings.startPage) {
                browser.load(url)
            }
            if !settings.welcomed {
                settings.welcomed = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.showWelcome() }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        browser.show()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        if let a = activity { ProcessInfo.processInfo.endActivity(a) }
    }

    // MARK: - 菜单栏图标

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "music.note.list", accessibilityDescription: "B站桌面字幕")
            button.toolTip = "B站桌面字幕（左键打开播放窗口，右键弹出菜单）"
            button.target = self
            button.action = #selector(statusClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    @objc private func statusClicked() {
        let type = NSApp.currentEvent?.type
        if type == .rightMouseUp || (NSApp.currentEvent?.modifierFlags.contains(.control) ?? false) {
            let menu = NSMenu()
            addLyricsItems(to: menu, statusBar: true)
            if let button = statusItem.button {
                menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY), in: button)
            }
        } else {
            browser.toggle()
        }
    }

    private func updateStatusTooltip() {
        statusItem.button?.toolTip = lyrics?.track?.query?.displayName ?? "B站桌面字幕"
    }

    // MARK: - 主菜单

    private func buildMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于B站桌面字幕", action: #selector(showAbout), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "使用帮助", action: #selector(showHelp), keyEquivalent: "?").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出B站桌面字幕", action: #selector(quitApp), keyEquivalent: "q").target = self
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "显示")
        viewMenu.addItem(withTitle: "播放窗口", action: #selector(showBrowser), keyEquivalent: "1").target = self
        viewMenu.addItem(withTitle: "隐藏播放窗口（音乐继续）", action: #selector(hideBrowser), keyEquivalent: "h").target = self
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: "显示/隐藏桌面字幕", action: #selector(toggleLyrics), keyEquivalent: "2").target = self
        viewItem.submenu = viewMenu
        main.addItem(viewItem)

        let lyricsItem = NSMenuItem()
        let lm = NSMenu(title: "字幕")
        lm.delegate = self
        lyricsItem.submenu = lm
        lyricsMainMenu = lm
        main.addItem(lyricsItem)

        let helpItem = NSMenuItem()
        let helpMenu = NSMenu(title: "帮助")
        helpMenu.addItem(withTitle: "使用帮助", action: #selector(showHelp), keyEquivalent: "?").target = self
        helpItem.submenu = helpMenu
        main.addItem(helpItem)

        NSApp.mainMenu = main
        NSApp.windowsMenu = nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === lyricsMainMenu else { return }
        menu.removeAllItems()
        addLyricsItems(to: menu, statusBar: false)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { true }

    private func addLyricsItems(to menu: NSMenu, statusBar: Bool) {
        @discardableResult func add(_ title: String, _ action: Selector, state: NSControl.StateValue = .off, tag: Int = 0) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.state = state
            item.tag = tag
            return item
        }
        if statusBar {
            add(browser.isVisible ? "隐藏播放窗口（音乐继续播放）" : "显示播放窗口", #selector(toggleBrowser))
            menu.addItem(.separator())
            add("播放 / 暂停", #selector(togglePlay))
            add("上一个视频", #selector(playPrev))
            add("下一个视频", #selector(playNext))
            menu.addItem(.separator())
        }
        add(settings.lyricsVisible ? "隐藏桌面字幕" : "显示桌面字幕", #selector(toggleLyrics))
        let fontItem = add("字幕字号", #selector(noop))
        let fontMenu = NSMenu(title: "字幕字号")
        for preset in FontPreset.allCases {
            let item = fontMenu.addItem(withTitle: "\(preset.rawValue)（\(Int(preset.size)) 号）", action: #selector(setFont(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.rawValue
            item.state = settings.fontPreset == preset ? .on : .off
        }
        fontItem.submenu = fontMenu
        let colorItem = add("字幕颜色", #selector(noop))
        colorItem.submenu = colorMenu.menu()
        add("显示翻译（双语字幕）", #selector(toggleBilingual), state: settings.bilingual ? .on : .off)
        add("繁体字幕自动转为简体", #selector(toggleSimplified), state: settings.toSimplified ? .on : .off)
        menu.addItem(.separator())
        add("字幕提前 0.5 秒", #selector(offsetEarlier))
        add("字幕延后 0.5 秒", #selector(offsetLater))
        add("重置字幕偏移（当前 \(formatOffset(lyrics?.lyricOffset ?? 0))）", #selector(resetOffset))
        menu.addItem(.separator())
        add("搜索字幕…（字幕不对时用这个）", #selector(openSearch))
        add("恢复自动匹配", #selector(resetOverride))
        add("锁定字幕（鼠标可穿透）", #selector(toggleLock), state: settings.locked ? .on : .off)
        if statusBar {
            menu.addItem(.separator())
            add("开机自动启动", #selector(toggleAutoLaunch), state: settings.autoLaunchEnabled ? .on : .off)
            add("直连 B 站（不使用系统代理）", #selector(toggleDirectConnection), state: settings.directConnection ? .on : .off)
            // 语音识别模型（给没有字幕的视频生成字幕用）不在本机时才显示
            if WhisperEngine.availableModel() == nil {
                add("下载语音识别模型（约 1.6 GB）…", #selector(downloadModel))
            }
            add("使用帮助", #selector(showHelp))
            menu.addItem(.separator())
            add("退出B站桌面字幕", #selector(quitApp))
        }
    }

    private func formatOffset(_ v: Double) -> String {
        v == 0 ? "无" : String(format: "%@%.1f 秒", v > 0 ? "提前 " : "延后 ", abs(v))
    }

    // MARK: - 动作

    @objc private func noop() {}

    @objc private func showBrowser() { browser.show() }

    @objc private func hideBrowser() { browser.hide() }

    @objc private func toggleBrowser() { browser.toggle() }

    @objc private func toggleLyrics() {
        settings.lyricsVisible.toggle()
        lyrics.refresh()
    }

    @objc private func togglePlay() { browser.control("toggle") }
    @objc private func playPrev() { browser.control("prev") }
    @objc private func playNext() { browser.control("next") }

    @objc private func setFont(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let preset = FontPreset(rawValue: raw) else { return }
        settings.fontPreset = preset
        lyrics.refresh()
    }

    @objc private func downloadModel() {
        let alert = NSAlert()
        alert.messageText = "下载语音识别模型？"
        alert.informativeText = "给没有字幕的视频自动生成字幕（以及识别歌曲合集）需要本机的语音识别模型。\n\n"
            + "模型约 1.6 GB，只需下载一次，下载后识别完全在本机进行，视频的声音不会上传。"
        alert.addButton(withTitle: "下载")
        alert.addButton(withTitle: "取消")
        AppDelegate.activateApp()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        startModelDownload()
    }

    /// 播放的内容需要语音识别、但本机还没有模型：在播放窗口上询问一次要不要下载。
    /// 播放窗口藏着（或者上面已经有别的话框）时不弹，歌词面板上的提示会指去菜单栏菜单。
    private func offerModelDownload() {
        guard !modelOffered, browser.isVisible, let window = browser.window, window.attachedSheet == nil else { return }
        modelOffered = true
        AppLog.note("没有语音识别模型：询问是否下载")
        let alert = NSAlert()
        alert.messageText = "下载语音识别模型？"
        alert.informativeText = "这个视频需要语音识别才能显示字幕。\n\n"
            + "模型约 1.6 GB，只需下载一次。下载后识别完全在本机进行，视频的声音不会上传。\n\n"
            + "选「暂不」的话，以后可以在菜单栏音符图标的右键菜单里下载。"
        alert.addButton(withTitle: "下载")
        alert.addButton(withTitle: "暂不")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.startModelDownload() }
        }
    }

    /// 下载语音识别模型：进度显示在歌词面板上，完成后重新匹配当前视频。
    private func startModelDownload() {
        modelOffered = true
        Task { @MainActor [weak self] in
            do {
                let path = try await WhisperEngine.ensureModel { progress in
                    DispatchQueue.main.async { self?.lyrics.showTransientStatus("正在下载语音识别模型（\(Int(progress * 100))%）…") }
                }
                self?.lyrics.showTransientStatus(nil)
                self?.lyrics.retryResolve()
                AppLog.note("语音识别模型已下载：\((path as NSString).lastPathComponent)")
                let done = NSAlert()
                done.messageText = "语音识别模型已就绪"
                done.informativeText = "已保存：\((path as NSString).lastPathComponent)。现在可以给没有字幕的视频自动生成字幕了。"
                done.addButton(withTitle: "好")
                AppDelegate.activateApp()
                done.runModal()
            } catch {
                self?.lyrics.showTransientStatus(nil)
                AppLog.note("语音识别模型下载失败：\(error.localizedDescription)")
                let fail = NSAlert()
                fail.messageText = "模型下载失败"
                fail.informativeText = error.localizedDescription + "\n\n请检查网络后重试。"
                fail.addButton(withTitle: "好")
                AppDelegate.activateApp()
                fail.runModal()
            }
        }
    }

    @objc private func toggleBilingual() {
        settings.bilingual.toggle()
        lyrics.refresh()
    }

    @objc private func toggleSimplified() {
        settings.toSimplified.toggle()
        lyrics.resetOverrideAndResolve()
    }

    @objc private func toggleLock() {
        lyrics.setLocked(!settings.locked)
    }

    @objc private func offsetEarlier() { lyrics.adjustOffset(by: 0.5) }
    @objc private func offsetLater() { lyrics.adjustOffset(by: -0.5) }
    @objc private func resetOffset() { lyrics.resetOffset() }

    @objc private func resetOverride() { lyrics.resetOverrideAndResolve() }

    @objc private func openSearch() {
        openSearchAction(keyword: lyrics.manualSearchKeyword())
    }

    @objc private func toggleAutoLaunch() {
        do {
            try settings.setAutoLaunch(!settings.autoLaunchEnabled)
        } catch {
            let alert = NSAlert(error: error)
            alert.beginSheetModal(for: browser.window ?? helpWindow ?? NSWindow(), completionHandler: nil)
        }
    }

    @objc private func toggleDirectConnection() {
        let turningOn = !settings.directConnection
        settings.directConnection = turningOn
        HTTP.reloadSession()
        guard !turningOn else {
            browser.useDirectConnection() // 打开：立即生效，网页重新加载
            return
        }
        // 取消：网页组件被指定过代理后，运行中改不回"使用系统代理"，要重启软件才恢复（重启前网页照常走直连）
        guard !TestHooks.isRequested(arguments) else { return }
        let alert = NSAlert()
        alert.messageText = "已取消直连"
        alert.informativeText = "重新启动软件后，网页会恢复使用系统代理。\n\n"
            + "（系统的网页组件一旦被指定了连接方式，运行中就改不回来，所以需要重启一次。登录状态会保留，并回到现在的页面。）"
        alert.addButton(withTitle: "立即重启")
        alert.addButton(withTitle: "稍后手动重启")
        AppDelegate.activateApp()
        if alert.runModal() == .alertFirstButtonReturn { relaunch() }
    }

    /// 重新启动软件，并回到当前页面
    private func relaunch() {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else { return } // 不在 .app 里运行（命令行调试）时不重启
        settings.lastURL = browserController.webView.url?.absoluteString
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { _, _ in }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { NSApp.terminate(nil) }
    }

    @objc private func showAbout() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let alert = NSAlert()
        alert.messageText = "B站桌面字幕"
        alert.informativeText = "版本 \(version)\n\n在自带的播放窗口里打开 B 站听歌、听讲解，字幕会悬浮显示在桌面上。\n字幕来源：网易云音乐、QQ 音乐、LRCLIB。\n\n开源项目（MIT 许可）：https://github.com/YihangQiu/Bili-Listen"
        alert.addButton(withTitle: "好")
        if browser.isVisible, let window = browser.window {
            alert.beginSheetModal(for: window, completionHandler: nil)
        } else {
            alert.runModal()
        }
    }

    @objc private func showHelp() {
        if helpWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 520),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "使用帮助 · B站桌面字幕"
            window.tabbingMode = .disallowed
            let scroll = NSScrollView()
            let text = NSTextView()
            text.isEditable = false
            text.isSelectable = true
            text.drawsBackground = false
            text.textContainerInset = NSSize(width: 16, height: 16)
            text.string = HelpText.content
            text.font = NSFont.systemFont(ofSize: 14)
            text.isRichText = false
            scroll.documentView = text
            scroll.hasVerticalScroller = true
            scroll.translatesAutoresizingMaskIntoConstraints = false
            window.contentView?.addSubview(scroll)
            NSLayoutConstraint.activate([
                scroll.topAnchor.constraint(equalTo: window.contentView!.topAnchor),
                scroll.bottomAnchor.constraint(equalTo: window.contentView!.bottomAnchor),
                scroll.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor),
            ])
            window.center()
            helpWindow = window
        }
        helpWindow?.makeKeyAndOrderFront(nil)
        AppDelegate.activateApp()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func showWelcome() {
        guard let window = browser.window else { return }
        let alert = NSAlert()
        alert.messageText = "欢迎使用B站桌面字幕"
        alert.informativeText = "1. 在这个播放窗口里打开 B 站，找想听的视频点播放（和网页一样，可以登录）。\n\n2. 字幕会自动悬浮显示在屏幕下方，跟着播放滚动。播放窗口可以关掉或最小化，音乐不会停。\n\n3. 屏幕右上角菜单栏的音符图标：左键打开播放窗口，右键打开设置菜单（字号、字幕偏移、手动搜索字幕等）。\n\n4. 听讲解、访谈这类视频时会用语音识别生成字幕。第一次需要下载识别模型（约 1.6 GB，只下载一次，识别在本机完成），软件到时会询问。"
        alert.addButton(withTitle: "开始使用")
        alert.beginSheetModal(for: window, completionHandler: nil)
    }

    static func activateApp() {
        if #available(macOS 14.0, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
    }

    // MARK: - 供测试钩子调用

    /// 测试：模拟"从调色盘选了颜色"（part: 0 高亮 1 未唱 2 描边），返回调色面板是否正常打开
    func openColorPickerForTest(part: Int) {
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.tag = [0, 1, 2][part]
        colorMenu.perform(NSSelectorFromString("pick:"), with: item)
        NSColorPanel.shared.color = NSColor(hex: "#123456") ?? .black
        colorMenu.perform(NSSelectorFromString("colorChanged:"), with: NSColorPanel.shared)
    }

    var colorPickerTargetForTest: Bool { AppSettings.shared.lyricColors.text == "#123456" }


    var browserController: BrowserWindowController { browser }

    var statusMenuForTest: NSMenu {
        let menu = NSMenu()
        addLyricsItems(to: menu, statusBar: true)
        return menu
    }

    /// 测试：重启软件并回到当前页面
    func relaunchForTest() { relaunch() }

    /// 测试：和在菜单里点「直连 B 站」是同一个动作
    func toggleDirectConnectionForTest() {
        toggleDirectConnection()
    }

    func openSearchForTest(keyword: String) {
        openSearchAction(keyword: keyword)
    }

    func pickSearchResultForTest(_ row: Int) {
        searchWindow?.pickRow(row)
    }

    private func openSearchAction(keyword: String) {
        if searchWindow == nil { searchWindow = SearchWindowController() }
        searchWindow?.onPick = { [weak self] candidate in self?.lyrics.applyOverride(candidate) }
        searchWindow?.onResults = { [weak self] count in self?.testHooks?.searchResultsArrived(count) }
        searchWindow?.open(keyword: keyword, videoDuration: lyrics.currentState.duration)
    }
}

/// 「使用帮助」窗口显示的说明：构建时打包进来的 resources/Help.txt（Resources/使用说明.txt）。
/// 找不到文件时（比如直接运行裸的可执行文件）才用下面这段简短的内置说明。
enum HelpText {
    static let content: String = {
        if let url = Bundle.main.url(forResource: "使用说明", withExtension: "txt"),
           let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
            return text
        }
        return """
        B站桌面字幕 · 使用帮助

        1. 在本软件的播放窗口里打开 B 站，找想听的视频点播放，歌词/字幕会悬浮显示在屏幕下方。
        2. 屏幕右上角菜单栏的音符图标：左键打开播放窗口，右键打开功能菜单。

        完整说明见项目主页：https://github.com/YihangQiu/Bili-Listen
        """
    }()
}
