import AppKit
import WebKit

/// 内置浏览器窗口：在里面打开 B 站，并通过注入脚本获取播放状态。
/// 浏览器身份（User-Agent）。
///
/// WKWebView 默认的 UA 只有 "AppleWebKit/605.1.15 (KHTML, like Gecko)"，没有 "Version/x Safari/y"，
/// B 站首页会把它当成古老浏览器并跳转到"浏览器版本过低"提示页。这里按本机真实 Safari 的版本补全。
enum UserAgent {
    static let fallback = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.6 Safari/605.1.15"

    static let safari: String = {
        guard let path = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari")?.path,
              let info = NSDictionary(contentsOf: URL(fileURLWithPath: path).appendingPathComponent("Contents/Info.plist")),
              let version = info["CFBundleShortVersionString"] as? String, version.contains("."),
              Double(version.split(separator: ".").first ?? "") ?? 0 >= 16
        else { return fallback }
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(version) Safari/605.1.15"
    }()
}

/// 把网页脚本消息转发给控制器（避免在 init 之前引用 self）。
final class ScriptMessageRelay: NSObject, WKScriptMessageHandler {
    var onMessage: ((Any) -> Void)?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        onMessage?(message.body)
    }
}

final class BrowserWindowController: NSWindowController, WKNavigationDelegate, WKUIDelegate,
                                     NSWindowDelegate {
    let webView: WKWebView
    var onState: ((PlaybackState) -> Void)?
    var onNavigationFinished: ((URL?) -> Void)?

    private let urlField = NSTextField()
    private let backButton = NSButton(frame: .zero)
    private let forwardButton = NSButton(frame: .zero)
    private let reloadButton = NSButton(frame: .zero)
    private let homeButton = NSButton(frame: .zero)
    private let externalButton = NSButton(frame: .zero)
    private let searchButton = NSButton(frame: .zero)
    private let headerView = NSView()
    private let relay = ScriptMessageRelay()
    private var loading = false
    private var errorRetries = 0
    /// 打开「直连」后要重新加载的页面，以及"加载回来了没有"的重试状态
    private var pendingReloadURL: URL?
    private var resetReloadFinishes = 0
    private var reloadDeadline = Date.distantPast
    private var cookieTimer: Timer?

    init() {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsAirPlayForMediaPlayback = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        // 允许网页使用全屏 API（播放器全屏按钮）
        let fullscreenSetter = NSSelectorFromString("setElementFullscreenEnabled:")
        if config.preferences.responds(to: fullscreenSetter) {
            config.preferences.setValue(true, forKey: "elementFullscreenEnabled")
        }
        config.userContentController.addUserScript(WKUserScript(
            source: BridgeScript.source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController.add(relay, name: BridgeScript.messageHandlerName)
        // 直连（不使用系统代理）要在开始加载网页之前设好
        if AppSettings.shared.directConnection { DirectConnection.enable(on: config.websiteDataStore) }

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1180, height: 720), configuration: config)
        webView.customUserAgent = UserAgent.safari
        self.webView = webView

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "B站桌面字幕"
        window.minSize = NSSize(width: 720, height: 480)
        window.tabbingMode = .disallowed
        window.isRestorable = false
        window.backgroundColor = NSColor.windowBackgroundColor
        super.init(window: window)

        webView.navigationDelegate = self
        webView.uiDelegate = self
        window.delegate = self
        relay.onMessage = { [weak self] body in self?.onState?(PlaybackState(message: body)) }
        buildLayout()
        if let saved = AppSettings.shared.browserFrame, saved.width >= 700, saved.height >= 450 {
            window.setFrame(saved, display: false)
        } else {
            window.center()
        }
        // 确保窗口在屏幕可见范围内
        if !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) { window.center() }

        cookieTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.syncCookies()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        cookieTimer?.invalidate()
    }

    // MARK: - 对外接口

    func load(_ url: URL) {
        errorRetries = 0
        webView.load(URLRequest(url: url))
    }

    /// 打开「直连」时调用：网页改走进程内的中转，并重新加载当前页面。
    /// 改完代理后，网页组件会继续复用切换前建好的旧连接（B 站主站就还是走老线路），
    /// 所以要先把它的网络进程结束掉，让所有连接重新建立；网络进程重启要一点时间，页面没回来就再试几次。
    /// （取消直连没法在运行中做到：网页组件一旦被指定了代理就改不回来，要重启软件。）
    func useDirectConnection() {
        DirectConnection.enable(on: webView.configuration.websiteDataStore)
        let store = webView.configuration.websiteDataStore
        let terminate = NSSelectorFromString("_terminateNetworkProcess")
        if store.responds(to: terminate) { store.perform(terminate) }
        AppLog.note("已打开直连，重新加载页面")
        pendingReloadURL = webView.url.flatMap { ["http", "https"].contains($0.scheme ?? "") ? $0 : nil }
            ?? URL(string: AppSettings.shared.startPage)
        resetReloadFinishes = 0
        reloadDeadline = Date().addingTimeInterval(25)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.reloadUntilBack() }
    }

    /// 网络进程重启期间页面可能加载失败：没回来就隔一会儿再加载一次，最多等 25 秒
    private func reloadUntilBack() {
        guard let target = pendingReloadURL else { return }
        let title = webView.title ?? ""
        let back = resetReloadFinishes >= 2 || (resetReloadFinishes >= 1 && !title.isEmpty && !title.contains("出错"))
        if back || Date() > reloadDeadline {
            if !back { AppLog.note("打开直连后页面没有加载回来（已重试）") }
            pendingReloadURL = nil
            return
        }
        // 有加载正在进行就先等它，否则再加载一次
        if !loading { webView.load(URLRequest(url: target)) }
        DispatchQueue.main.asyncAfter(deadline: .now() + (loading ? 1.0 : 2.5)) { [weak self] in self?.reloadUntilBack() }
    }

    func loadString(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return }
        if let u = URL(string: t), let scheme = u.scheme, scheme == "http" || scheme == "https" {
            load(u)
        } else if !t.contains(" "), let u = URL(string: "https://" + t), u.host != nil {
            load(u)
        } else {
            let q = t.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? t
            if let u = URL(string: "https://search.bilibili.com/all?keyword=\(q)") { load(u) }
        }
    }

    func show() {
        guard let window else { return }
        if !window.isVisible { window.makeKeyAndOrderFront(nil) }
        AppDelegate.activateApp()
        window.makeFirstResponder(webView)
    }

    func hide() {
        window?.orderOut(nil)
    }

    var isVisible: Bool { window?.isVisible ?? false }

    /// 供自动化测试：模拟点击红色关闭按钮（应只隐藏窗口，音乐继续）。
    func performCloseForTest() {
        window?.performClose(nil)
    }

    func toggle() {
        if isVisible { hide() } else { show() }
    }

    func evaluate(_ js: String, completion: ((Any?) -> Void)? = nil) {
        webView.evaluateJavaScript(js) { result, _ in completion?(result) }
    }

    func control(_ cmd: String) {
        evaluate(BridgeScript.control(cmd))
    }

    var currentURL: URL? { webView.url }

    // MARK: - 界面

    private func buildLayout() {
        guard let window, let content = window.contentView else { return }
        content.wantsLayer = true

        let header = headerView
        header.wantsLayer = true
        header.translatesAutoresizingMaskIntoConstraints = false
        webView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(header)
        content.addSubview(webView)

        configureButton(backButton, symbol: "chevron.left", tooltip: "后退", action: #selector(goBack))
        configureButton(forwardButton, symbol: "chevron.right", tooltip: "前进", action: #selector(goForward))
        configureButton(reloadButton, symbol: "arrow.clockwise", tooltip: "刷新", action: #selector(reloadPage))
        configureButton(homeButton, symbol: "house", tooltip: "B站首页", action: #selector(goHome))
        configureButton(externalButton, symbol: "arrow.up.forward.square", tooltip: "用默认浏览器打开当前页面", action: #selector(openExternal))
        configureButton(searchButton, symbol: "magnifyingglass", tooltip: "打开搜索结果", action: #selector(urlEntered))

        urlField.placeholderString = "输入 B 站链接或搜索关键词，按回车打开"
        urlField.font = NSFont.systemFont(ofSize: 13)
        urlField.lineBreakMode = .byTruncatingMiddle
        urlField.cell?.isScrollable = true
        urlField.cell?.usesSingleLineMode = true
        urlField.cell?.sendsActionOnEndEditing = false
        urlField.isBordered = false
        urlField.isBezeled = false
        urlField.drawsBackground = true
        urlField.backgroundColor = NSColor.black.withAlphaComponent(0.06)
        urlField.wantsLayer = true
        urlField.layer?.cornerRadius = 8
        urlField.layer?.masksToBounds = true
        urlField.target = self
        urlField.action = #selector(urlEntered)
        urlField.translatesAutoresizingMaskIntoConstraints = false
        let fieldWrap = NSView()
        fieldWrap.translatesAutoresizingMaskIntoConstraints = false
        fieldWrap.addSubview(urlField)
        header.addSubview(fieldWrap)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 44),
            webView.topAnchor.constraint(equalTo: header.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: content.bottomAnchor),

            backButton.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 12),
            backButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            forwardButton.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: 6),
            forwardButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            reloadButton.leadingAnchor.constraint(equalTo: forwardButton.trailingAnchor, constant: 6),
            reloadButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            fieldWrap.leadingAnchor.constraint(equalTo: reloadButton.trailingAnchor, constant: 10),
            fieldWrap.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            fieldWrap.heightAnchor.constraint(equalToConstant: 28),
            searchButton.leadingAnchor.constraint(equalTo: fieldWrap.trailingAnchor, constant: 6),
            searchButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            homeButton.leadingAnchor.constraint(equalTo: searchButton.trailingAnchor, constant: 6),
            homeButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            externalButton.leadingAnchor.constraint(equalTo: homeButton.trailingAnchor, constant: 6),
            externalButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -12),
            externalButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            urlField.leadingAnchor.constraint(equalTo: fieldWrap.leadingAnchor, constant: 8),
            urlField.trailingAnchor.constraint(equalTo: fieldWrap.trailingAnchor, constant: -8),
            urlField.topAnchor.constraint(equalTo: fieldWrap.topAnchor),
            urlField.bottomAnchor.constraint(equalTo: fieldWrap.bottomAnchor),
        ])
        updateNavigationButtons()
    }

    private func configureButton(_ button: NSButton, symbol: String, tooltip: String, action: Selector) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.imageScaling = .scaleProportionallyDown
        button.bezelStyle = .texturedRounded
        button.isBordered = true
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 34).isActive = true
        headerView.addSubview(button)
    }

    private func updateNavigationButtons() {
        backButton.isEnabled = webView.canGoBack
        forwardButton.isEnabled = webView.canGoForward
        reloadButton.image = NSImage(systemSymbolName: loading ? "xmark" : "arrow.clockwise",
                                    accessibilityDescription: loading ? "停止加载" : "刷新")
        reloadButton.toolTip = loading ? "停止加载" : "刷新"
        if window?.firstResponder !== urlField.currentEditor(), let url = webView.url {
            urlField.stringValue = url.absoluteString
        }
    }

    // MARK: - 动作

    @objc private func goBack() {
        if let item = webView.backForwardList.backItem { webView.go(to: item) }
    }

    @objc private func goForward() {
        if let item = webView.backForwardList.forwardItem { webView.go(to: item) }
    }

    @objc private func reloadPage() {
        if loading { webView.stopLoading() } else { webView.reload() }
    }

    @objc private func goHome() {
        if let url = URL(string: AppSettings.shared.startPage) { load(url) }
    }

    @objc private func openExternal() {
        if let url = webView.url { NSWorkspace.shared.open(url) }
    }

    @objc private func urlEntered() {
        if window?.firstResponder === urlField.currentEditor() { window?.makeFirstResponder(webView) }
        loadString(urlField.stringValue)
    }

    // MARK: - Cookie 同步

    func syncCookies() {
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
            for cookie in cookies { HTTPCookieStorage.shared.setCookie(cookie) }
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url, let scheme = url.scheme?.lowercased() else {
            decisionHandler(.allow)
            return
        }
        if ["http", "https", "about", "blob", "data"].contains(scheme) {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loading = true
        if let url = webView.url { urlField.stringValue = url.absoluteString }
        updateNavigationButtons()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        updateNavigationButtons()
        syncCookies()
        if pendingReloadURL != nil { resetReloadFinishes += 1 }
        onNavigationFinished?(webView.url)
        checkForErrorPage()
    }

    /// B 站偶尔会返回"出错啦"拦截页（多为临时风控），延迟几秒自动刷新重试。
    private func checkForErrorPage() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            self.webView.evaluateJavaScript("document.title + '\n' + location.href") { [weak self] result, _ in
                guard let self, let text = result as? String else { return }
                let lines = text.components(separatedBy: "\n")
                let title = lines.first ?? ""
                let url = lines.count > 1 ? lines[1] : ""
                guard title.contains("出错") || title.contains("-412") || title.contains("请求被拦截") || title.contains("访问被拒绝") else { return }
                guard url.contains("bilibili.com") else { return }
                guard self.errorRetries < 3 else { return }
                self.errorRetries += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                    self?.webView.reload()
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        handleLoadFailure(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleLoadFailure(error)
    }

    private func handleLoadFailure(_ error: Error) {
        loading = false
        updateNavigationButtons()
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && (nsError.code == 102 || nsError.code == 204) { return }
        if pendingReloadURL != nil { return } // 打开「直连」后网络进程正在重启：不显示错误页，由 reloadUntilBack 重试
        if webView.url == nil { return }
        let message = (error as NSError).localizedDescription
        let url = webView.url?.absoluteString.replacingOccurrences(of: "'", with: "%27") ?? ""
        let html = """
        <html><head><meta charset="utf-8"><style>
        body { font-family: -apple-system, "PingFang SC"; text-align: center; padding-top: 120px; color: #333; }
        h1 { font-size: 22px; font-weight: 600; } p { color: #777; } a { color: #fb7299; font-size: 15px; }
        </style></head><body>
        <h1>页面加载失败</h1><p>\(message)</p><p><a href="\(url)">点击重试</a></p>
        </body></html>
        """
        webView.loadHTMLString(html, baseURL: webView.url)
    }

    // MARK: - WKUIDelegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "http" || scheme == "https" {
                webView.load(URLRequest(url: url))
            } else {
                NSWorkspace.shared.open(url)
            }
        }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        guard let window else { completionHandler(); return }
        let alert = NSAlert()
        alert.messageText = "网页提示"
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.beginSheetModal(for: window) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        guard let window else { completionHandler(false); return }
        let alert = NSAlert()
        alert.messageText = "网页询问"
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { response in completionHandler(response == .alertFirstButtonReturn) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        guard let window else { completionHandler(nil); return }
        let alert = NSAlert()
        alert.messageText = "网页要求输入"
        alert.informativeText = prompt
        alert.addButton(withTitle: "好")
        alert.addButton(withTitle: "取消")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        input.stringValue = defaultText ?? ""
        alert.accessoryView = input
        alert.beginSheetModal(for: window) { response in
            completionHandler(response == .alertFirstButtonReturn ? input.stringValue : nil)
        }
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // 点红色关闭按钮只隐藏窗口，音乐继续播放
        sender.orderOut(nil)
        return false
    }

    func windowDidMove(_ notification: Notification) {
        saveFrame()
    }

    func windowDidResize(_ notification: Notification) {
        saveFrame()
    }

    private func saveFrame() {
        guard let window else { return }
        if window.isVisible && !window.isMiniaturized && window.frame.width >= 700 {
            AppSettings.shared.browserFrame = window.frame
        }
    }
}
