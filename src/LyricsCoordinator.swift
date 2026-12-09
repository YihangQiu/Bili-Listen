import AppKit

/// 当前曲目的歌词状态。
struct TrackInfo {
    var key: String
    var query: TrackQuery?
    var lyric: Lyric?
    var note: String?
    var resolving = false
    /// 后台还在生成字幕/歌词时的状态文字，如"正在生成字幕（35%）…"
    var pending: String?
}

/// 把网页播放状态 → 歌词匹配 → 桌面字幕面板 串起来（全部在主线程使用）。
final class LyricsCoordinator: NSObject, NSWindowDelegate {
    let panel: LyricsPanel
    let view = LyricsView()
    let settings: AppSettings
    let store: LyricsStore

    private var state = PlaybackState()
    private(set) var track: TrackInfo?
    private var resolveTask: Task<Void, Never>?
    private var hideWorkItem: DispatchWorkItem?
    private var timer: Timer?
    private(set) var lyricOffset: Double = 0
    var onTrackChanged: ((TrackInfo?) -> Void)?
    var onPlaybackChanged: ((PlaybackState) -> Void)?
    /// 播放的内容需要语音识别、但本机还没有识别模型（界面据此询问是否下载）
    var onModelMissing: (() -> Void)?

    init(settings: AppSettings = .shared, store: LyricsStore = .shared) {
        self.settings = settings
        self.store = store
        let size = LyricsPanel.size(for: settings.fontPreset)
        panel = LyricsPanel(contentRect: NSRect(origin: .zero, size: size))
        super.init()
        view.frame = NSRect(origin: .zero, size: size)
        view.fontPreset = settings.fontPreset
        view.showTranslation = settings.bilingual
        view.colors = settings.resolvedColors
        panel.contentView = view
        panel.delegate = self
        panel.ignoresMouseEvents = settings.locked
        view.onDoubleClick = { [weak self] in self?.setLocked(!(self?.settings.locked ?? false)) }
        restorePosition()
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in self?.tick() }
    }

    var currentState: PlaybackState { state }
    var isPlaying: Bool { !state.noVideo && !state.paused }

    // MARK: - 播放状态

    func apply(_ newState: PlaybackState) {
        // 同一个视频里大幅拖动了进度：后台识别优先处理跳到的位置
        if newState.trackKey == state.trackKey, abs(newState.time - state.time) > 30 {
            TranscriptService.shared.updatePriority(newState.time)
        }
        state = newState
        onPlaybackChanged?(newState)
        guard settings.lyricsVisible else { return }
        guard !newState.noVideo, newState.isVideoPage else {
            scheduleHide()
            return
        }
        cancelHide()
        if newState.trackKey != track?.key {
            startResolve(for: newState)
        }
        showIfNeeded()
    }

    func control(_ cmd: String, in browser: BrowserWindowController?) {
        browser?.control(cmd)
    }

    // MARK: - 歌词匹配

    private func startResolve(for s: PlaybackState) {
        resolveTask?.cancel()
        TranscriptService.shared.cancelAll()
        let key = s.trackKey
        var info = TrackInfo(key: key)
        info.resolving = true
        track = info
        lyricOffset = store.offset(for: key)
        view.idle = true
        view.dimmed = s.paused
        view.currentText = "♪ " + pageTitle(s)
        view.nextText = "正在匹配字幕…"
        view.translationText = ""
        if let cached = store.loadTrack(key: key), let lyric = cached.lyric, LyricsResolver.isUsableCachedLyric(lyric) {
            finish(with: ResolveOutcome(query: cached.query, lyric: lyric, note: nil), key: key, fromCache: true)
            onTrackChanged?(track)
            return
        }
        onTrackChanged?(track)
        let store = self.store
        resolveTask = Task { [weak self] in
            let outcome = await LyricsResolver.resolve(state: s, store: store) { progress in
                // 后台生成字幕/歌词时先把已有的部分显示出来
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.track?.key == key, self.resolveTask?.isCancelled != true else { return }
                    self.applyProgress(progress, key: key)
                }
            }
            guard !Task.isCancelled else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.track?.key == key else { return }
                self.finish(with: outcome, key: key, fromCache: false)
            }
        }
    }

    /// 后台生成过程中收到的中间结果。
    private func applyProgress(_ progress: ResolveProgress, key: String) {
        guard track?.key == key else { return }
        var info = track ?? TrackInfo(key: key)
        info.resolving = true
        info.pending = progress.status
        if let lyric = progress.lyric, !lyric.lines.isEmpty {
            info.lyric = lyric
            info.note = nil
        } else if let status = progress.status {
            info.note = status
        }
        track = info
        if info.lyric == nil {
            view.idle = true
            view.currentText = "♪ " + pageTitle(state)
            view.nextText = info.pending ?? ""
            view.translationText = ""
        }
        onTrackChanged?(track)
    }

    private func finish(with outcome: ResolveOutcome, key: String, fromCache: Bool) {
        guard track?.key == key else { return }
        var info = track ?? TrackInfo(key: key)
        info.resolving = false
        info.pending = nil
        info.query = outcome.query
        if outcome.lyric?.lines.isEmpty == false {
            info.lyric = outcome.lyric
            info.note = nil
        } else {
            info.note = outcome.note ?? "没有找到字幕"
        }
        track = info
        view.idle = (info.lyric == nil)
        if info.lyric == nil {
            view.currentText = "♪ " + (outcome.query.displayName.isEmpty ? pageTitle(state) : outcome.query.displayName)
            view.nextText = info.note ?? ""
            view.translationText = ""
        }
        if !fromCache, let lyric = info.lyric, let q = info.query {
            store.saveTrack(StoredTrack(key: key, query: q, lyric: lyric, note: nil, savedAt: Date()))
        }
        if outcome.needsModel { onModelMissing?() }
        onTrackChanged?(track)
    }

    /// 用户在搜索窗口手动选择了歌词。
    func applyOverride(_ candidate: LyricCandidate) {
        guard let key = track?.key else { return }
        track?.note = "正在加载字幕…"
        track?.resolving = true
        onTrackChanged?(track)
        Task { [weak self] in
            let result = try? await LyricsResolver.fetch(candidate: candidate)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.track?.key == key else { return }
                self.track?.resolving = false
                if let lyric = result, !lyric.lines.isEmpty {
                    self.store.setOverride(candidate, for: key)
                    if self.track?.query == nil {
                        self.track?.query = TrackQuery(titles: [candidate.title], artists: [candidate.artist],
                                                       displayName: "\(candidate.title) - \(candidate.artist)",
                                                       videoDuration: self.state.duration, source: candidate.title)
                    }
                    self.finish(with: ResolveOutcome(query: self.track?.query ?? TrackQuery(), lyric: lyric, note: nil),
                                key: key, fromCache: false)
                } else {
                    self.track?.note = "字幕加载失败，请换一个试试"
                    self.track?.resolving = false
                    self.view.nextText = self.track?.note ?? ""
                    self.onTrackChanged?(self.track)
                }
            }
        }
    }

    /// 临时状态文字（比如"正在下载语音识别模型（30%）…"）：当前视频还没有歌词/字幕时显示在面板上。
    func showTransientStatus(_ text: String?) {
        guard var info = track, info.lyric == nil else { return }
        info.pending = text
        info.note = text ?? info.note
        track = info
        if info.lyric == nil {
            view.idle = true
            view.currentText = "♪ " + pageTitle(state)
            view.nextText = text ?? ""
        }
        onTrackChanged?(track)
    }

    /// 丢弃当前视频的缓存结果，重新匹配（比如刚下载好语音识别模型）。
    func retryResolve() {
        if let key = track?.key { store.removeTrack(key: key) }
        startResolve(for: state)
    }

    /// 清除手动指定，重新自动匹配。
    func resetOverrideAndResolve() {
        guard let key = track?.key else { return }
        store.setOverride(nil, for: key)
        store.removeTrack(key: key)
        startResolve(for: state)
    }

    func manualSearchKeyword() -> String {
        if let q = track?.query { return TitleParser.manualSearchKeyword(for: q) }
        return pageTitle(state)
    }

    private func pageTitle(_ s: PlaybackState) -> String {
        var t = s.pageTitle
        for suffix in ["_哔哩哔哩_bilibili", "-哔哩哔哩", "_bilibili"] where t.hasSuffix(suffix) { t.removeLast(suffix.count) }
        return TitleParser.cleanWhitespace(t)
    }

    // MARK: - 刷新歌词显示

    private func tick() {
        guard let info = track else { return }
        let time = state.currentTime() + lyricOffset
        view.dimmed = state.paused
        let idx = info.lyric?.index(at: time)
        // 播放位置的字幕还没生成出来（比如刚拖动到后面）：显示进度
        if let pending = info.pending, info.lyric == nil || idx == nil
            || (idx == info.lyric!.lines.count - 1 && time > info.lyric!.lines[idx!].end + 2.5) {
            // 播放位置的字幕还没生成：让后台优先处理这里
            TranscriptService.shared.updatePriority(state.time)
            view.idle = true
            view.currentText = "♪ " + pageTitle(state)
            view.nextText = pending
            view.translationText = ""
            view.sungUnits = 0
            return
        }
        guard let lyric = info.lyric else { return }
        view.idle = false
        guard let i = idx else {
            // 还没到第一句
            view.currentText = ""
            view.translationText = ""
            view.sungUnits = 0
            let first = lyric.lines.firstIndex { !$0.text.isEmpty }
            view.nextText = first.map { lyric.lines[$0].text } ?? ""
            return
        }
        let cur = lyric.lines[i]
        let curText = cur.text
        view.nextText = lyric.nextTextIndex(after: i).map { lyric.lines[$0].text } ?? ""
        view.translationText = cur.translation ?? ""
        view.currentText = curText
        // 语音识别/字幕没有逐字时间，不做高亮
        if info.lyric?.isGenerated == true { view.sungUnits = 0; return }
        if !cur.text.isEmpty, !state.paused {
            if let words = cur.words, !words.isEmpty {
                var units = 0
                for w in words {
                    if time >= w.end {
                        units += w.text.utf16.count
                    } else if time >= w.start {
                        let f = (time - w.start) / max(0.01, w.end - w.start)
                        units += Int(CGFloat(w.text.utf16.count) * CGFloat(f))
                        break
                    } else {
                        break
                    }
                }
                view.sungUnits = units
            } else {
                view.sungUnits = -1
                view.sungFraction = CGFloat((time - cur.start) / max(0.5, cur.end - cur.start))
            }
        } else {
            view.sungUnits = 0
        }
    }

    // MARK: - 显示/隐藏/位置

    func showIfNeeded() {
        guard settings.lyricsVisible, !state.noVideo, state.isVideoPage, track != nil else {
            panel.orderOut(nil)
            return
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func refresh() {
        view.fontPreset = settings.fontPreset
        view.showTranslation = settings.bilingual
        view.colors = settings.resolvedColors
        panel.ignoresMouseEvents = settings.locked
        let newSize = LyricsPanel.size(for: settings.fontPreset)
        var frame = panel.frame
        let center = NSMidX(frame)
        let bottom = frame.minY
        frame.size = newSize
        frame.origin.x = center - newSize.width / 2
        frame.origin.y = bottom
        panel.setFrame(frame, display: true)
        if settings.lyricsVisible {
            cancelHide()
            showIfNeeded()
        } else {
            panel.orderOut(nil)
        }
    }

    private func scheduleHide() {
        hideWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.state.noVideo || !self.state.isVideoPage else { return }
            self.panel.orderOut(nil)
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    private func cancelHide() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
    }

    private func restorePosition() {
        let size = panel.frame.size
        var origin: NSPoint? = settings.panelOrigin
        if let o = origin {
            let frame = NSRect(origin: o, size: size)
            if !NSScreen.screens.contains(where: { $0.frame.intersects(frame) }) { origin = nil }
        }
        if origin == nil, let screen = NSScreen.main {
            let v = screen.visibleFrame
            origin = NSPoint(x: NSMidX(v) - size.width / 2, y: v.minY + 36)
        }
        panel.setFrameOrigin(origin ?? .zero)
    }

    func windowDidMove(_ notification: Notification) {
        guard notification.object as? NSWindow === panel else { return }
        settings.panelOrigin = panel.frame.origin
    }

    // MARK: - 用户操作

    func setLocked(_ locked: Bool) {
        settings.locked = locked
        panel.ignoresMouseEvents = locked
        onTrackChanged?(track)
    }

    func adjustOffset(by delta: Double) {
        lyricOffset = max(-30, min(30, lyricOffset + delta))
        store.setOffset(lyricOffset, for: track?.key ?? "")
        onTrackChanged?(track)
    }

    func resetOffset() {
        lyricOffset = 0
        store.setOffset(0, for: track?.key ?? "")
        onTrackChanged?(track)
    }

    func hideNow() {
        panel.orderOut(nil)
    }

    /// 供自动化测试读取的状态快照。
    func snapshot() -> [String: Any] {
        var onScreen = false
        var layer = -1
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] {
            for w in list where (w[kCGWindowNumber as String] as? Int) == panel.windowNumber {
                onScreen = true
                layer = w[kCGWindowLayer as String] as? Int ?? -1
            }
        }
        var info: [String: Any] = [
            "trackKey": track?.key ?? "",
            "resolving": track?.resolving ?? false,
            "note": track?.note ?? "",
            "displayName": track?.query?.displayName ?? "",
            "offset": lyricOffset,
            "lyricSource": track?.lyric?.source ?? "",
            "lyricLines": track?.lyric?.lines.count ?? 0,
            "panelVisible": panel.isVisible,
            "panelOnScreen": onScreen,
            "panelLayer": layer,
            "panelFrame": NSStringFromRect(panel.frame),
            "panelIgnoresMouse": panel.ignoresMouseEvents,
            "currentText": view.currentText,
            "nextText": view.nextText,
            "translationText": view.translationText,
            "fontPreset": settings.fontPreset.rawValue,
            "locked": settings.locked,
            "pending": track?.pending ?? "",
            "colors": [settings.lyricColors.text, settings.lyricColors.highlight, settings.lyricColors.stroke],
            "log": AppLog.recent,
        ]
        if let s = try? JSONSerialization.data(withJSONObject: [
            "url": state.url, "bvid": state.bvid ?? "", "page": state.page, "time": state.currentTime(),
            "duration": state.duration, "paused": state.paused, "noVideo": state.noVideo, "rate": state.rate,
        ]) {
            info["playback"] = String(data: s, encoding: .utf8) ?? ""
        }
        return info
    }
}
