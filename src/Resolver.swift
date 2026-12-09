import Foundation

/// 注入脚本上报的网页播放状态。
struct PlaybackState: Equatable {
    var url: String = ""
    var pageTitle: String = ""
    var time: Double = 0
    var duration: Double = 0
    var paused: Bool = true
    var rate: Double = 1
    var ended: Bool = false
    var noVideo: Bool = true
    var partHint: Int? = nil
    var bvid: String? = nil
    var page: Int = 1
    /// 状态采样的时刻（用网页端的 Date.now()，和系统时钟一致，避免消息延迟/节流带来的误差）
    var sampledAt: Date = Date()

    init() {}

    init(message body: Any) {
        guard let dict = body as? [String: Any] else { return }
        if let sentAt = (dict["sentAt"] as? NSNumber)?.doubleValue, sentAt > 1e12 {
            sampledAt = Date(timeIntervalSince1970: sentAt / 1000.0)
        }
        url = dict["url"] as? String ?? ""
        pageTitle = dict["title"] as? String ?? ""
        time = (dict["time"] as? NSNumber)?.doubleValue ?? 0
        duration = (dict["duration"] as? NSNumber)?.doubleValue ?? 0
        paused = (dict["paused"] as? NSNumber)?.boolValue ?? true
        rate = (dict["rate"] as? NSNumber)?.doubleValue ?? 1
        ended = (dict["ended"] as? NSNumber)?.boolValue ?? false
        noVideo = (dict["noVideo"] as? NSNumber)?.boolValue ?? false
        partHint = (dict["part"] as? NSNumber)?.intValue
        let parsed = BiliURL.parse(url)
        bvid = parsed.bvid
        page = parsed.page ?? partHint ?? 1
    }

    /// 当前曲目唯一标识：BV号#分P
    var trackKey: String { "\(bvid ?? "page")#\(page)" }
    var isVideoPage: Bool { bvid != nil }

    /// 按"上次上报的时间 + 流逝时间"估算当前进度（秒）。
    func currentTime(now: Date = Date()) -> Double {
        if paused || ended || noVideo { return time }
        return time + max(0, now.timeIntervalSince(sampledAt)) * rate
    }
}

struct ResolveOutcome {
    var query: TrackQuery
    var lyric: Lyric?
    var note: String?
    /// 内容需要语音识别、但本机还没有下载识别模型（界面据此询问是否下载）
    var needsModel = false
}

/// 后台生成字幕/歌词过程中的中间进度。
struct ResolveProgress {
    /// 已经可以先显示的部分结果
    var lyric: Lyric?
    /// 状态文字，如 "正在生成字幕（35%）…"
    var status: String?
}

struct MatchScore {
    var total: Double
    var ok: Bool
    var detail: String
}

/// 歌词匹配：视频信息 → 关键词 → 多个歌词源搜索 → 打分选最优 → 下载解析。
enum LyricsResolver {
    static let providers: [LyricsProvider] = [NetEaseProvider(), QQMusicProvider(), LRCLIBProvider()]

    static func provider(named name: String) -> LyricsProvider? {
        providers.first { $0.name == name }
    }

    /// 识别出来的文字来源（没有逐字时间，不做逐字高亮）
    static let generatedSources = ["语音识别", "B站字幕", "合集歌词"]

    static func resolve(state: PlaybackState, videoInfo: BiliVideoInfo? = nil,
                        store: LyricsStore = .shared,
                        onPartial: ((ResolveProgress) -> Void)? = nil) async -> ResolveOutcome {
        guard let bvid = state.bvid else {
            let q = TrackQuery(displayName: state.pageTitle, skipReason: "当前不是视频播放页",
                               videoDuration: state.duration, source: state.pageTitle)
            return ResolveOutcome(query: q, lyric: nil, note: "打开一个 B 站视频后，这里会自动显示字幕")
        }
        var info = videoInfo
        if info == nil { info = try? await BiliAPI.videoInfo(bvid: bvid) }

        let query: TrackQuery
        var pageItem: BiliPage? = nil
        if let info {
            pageItem = info.page(state.page)
            query = TitleParser.make(videoTitle: info.title, owner: info.owner, partName: pageItem?.part,
                                     isMultiPart: info.pages.count > 1,
                                     duration: Double(pageItem?.duration ?? info.duration))
        } else {
            query = TitleParser.makeFromPageTitle(state.pageTitle, duration: state.duration)
        }

        // 用户手动指定过歌词
        if let chosen = store.override(for: state.trackKey) {
            if let lyric = try? await fetch(candidate: chosen) {
                return ResolveOutcome(query: query, lyric: lyric.lines.isEmpty ? nil : lyric,
                                      note: lyric.lines.isEmpty ? "手动选择的字幕获取失败，可重新搜索" : nil)
            }
        }
        // 一个视频里有多首歌：先识别唱歌内容，再给歌单里的每首歌对上真实歌词
        if query.isCollection, let info, let pageItem {
            return await resolveCollection(state: state, info: info, pageItem: pageItem, query: query, onPartial: onPartial)
        }
        // 不是单曲的视频（讲话、长视频、没有歌单的合集）：B站字幕 → 本地语音识别
        if let reason = query.skipReason {
            return await resolveCaptions(state: state, info: info, pageItem: pageItem, query: query, onPartial: onPartial)
                ?? ResolveOutcome(query: query, lyric: nil, note: reason)
        }
        // 讲解类视频
        if query.isTalk {
            return await resolveCaptions(state: state, info: info, pageItem: pageItem, query: query, onPartial: onPartial)
                ?? ResolveOutcome(query: query, lyric: nil, note: "视频信息获取失败")
        }

        // B 站字幕（时间轴最准，优先）——但要整段都覆盖才行，只覆盖一部分的留给后面的兜底流程去补
        if let info, let pageItem, let lyric = await bestSubtitle(bvid: info.bvid, cid: pageItem.cid, title: info.title, artist: info.owner),
           lyric.meaningfulLineCount >= 8,
           subtitleGaps(in: lyric, duration: Double(pageItem.duration), singing: false).isEmpty {
            var l = lyric
            l.title = query.titles.first ?? info.title
            l.artist = query.artists.first ?? ""
            return ResolveOutcome(query: query, lyric: l, note: nil)
        }

        var sawInstrumental = false
        for keyword in query.queries.prefix(4) {
            let sq = SearchQuery(keyword: keyword, title: query.titles.first, artist: query.artists.first)
            let candidates = await searchAll(sq, limit: 8)
            let ranked = candidates.map { ($0, score($0, query)) }.sorted { $0.1.total > $1.1.total }
            for (candidate, s) in ranked.prefix(4) where s.ok {
                guard let lyric = try? await fetch(candidate: candidate) else { continue }
                if !lyric.lines.isEmpty {
                    return ResolveOutcome(query: query, lyric: lyric, note: nil)
                }
                if lyric.instrumental { sawInstrumental = true }
            }
        }
        if sawInstrumental {
            return ResolveOutcome(query: query, lyric: nil, note: "找到的版本是伴奏/纯音乐，没有可显示的字幕")
        }
        // 歌词库里没有（翻唱、现场版、冷门歌曲）：退一步用字幕/识别出的歌词
        if let info, let pageItem, let outcome = await resolveCaptions(
            state: state, info: info, pageItem: pageItem, query: query, onPartial: onPartial),
           outcome.lyric != nil {
            return outcome
        }
        return ResolveOutcome(query: query, lyric: nil, note: "没找到匹配的字幕，可在菜单栏点「搜索字幕…」手动选择")
    }

    // MARK: - 歌词源搜索与打分

    static func searchAll(_ query: SearchQuery, limit: Int = 10) async -> [LyricCandidate] {
        var results: [LyricCandidate] = []
        await withTaskGroup(of: [LyricCandidate].self) { group in
            for p in providers {
                group.addTask {
                    if let list = try? await p.search(query, limit: limit), !list.isEmpty { return list }
                    // 歌词源偶发失败（限流/超时）时重试一次
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    return (try? await p.search(query, limit: limit)) ?? []
                }
            }
            for await r in group { results += r }
        }
        return results
    }

    static func fetch(candidate: LyricCandidate) async throws -> Lyric {
        guard let p = provider(named: candidate.provider) else { throw ProviderError.notFound }
        let lyric = try await p.lyrics(for: candidate)
        var result = lyric.removingHeaderLines(title: candidate.title, artist: candidate.artist)
        if AppSettings.shared.toSimplified { result = result.convertingToSimplified() }
        return result
    }

    static func normalize(_ s: String) -> String {
        nonAlnumRegex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
            .lowercased()
    }

    private static let nonAlnumRegex = try! NSRegularExpression(pattern: "[^\\p{L}\\p{N}]+", options: [])

    /// 给候选歌曲打分：时长接近度 45%、歌名 35%、歌手 20%。
    static func score(_ c: LyricCandidate, _ q: TrackQuery) -> MatchScore {
        var dur = 0.5
        if q.videoDuration > 0 && c.duration > 0 {
            let d = abs(c.duration - q.videoDuration)
            if d <= 5 { dur = 1 }
            else if d <= 20 { dur = 1 - (d - 5) / 15 * 0.4 }
            else if d <= 45 { dur = 0.6 - (d - 20) / 25 * 0.4 }
            else { dur = 0 }
        }
        var title = 0.0
        let ct = normalize(c.title)
        if !ct.isEmpty {
            for t in q.titles {
                let nt = normalize(t)
                if nt.isEmpty { continue }
                if ct == nt { title = 1; break }
                if nt.count >= 2 && (ct.contains(nt) || nt.contains(ct)) { title = max(title, 0.7) }
            }
        }
        var artist = q.artists.isEmpty ? 0.6 : 0.0
        let ca = normalize(c.artist)
        if !ca.isEmpty {
            for a in q.artists {
                let na = normalize(a)
                if na.isEmpty { continue }
                if ca == na { artist = 1; break }
                if na.count >= 2 && (ca.contains(na) || na.contains(ca)) { artist = max(artist, 0.8) }
            }
        }
        // 视频本身不是伴奏/纯音乐时，避开这类版本
        if title > 0 {
            let combined = (c.title + " " + c.album).lowercased()
            let markers = ["伴奏", "instrumental", "karaoke", "纯音乐", "无人声", "off vocal", "纯伴奏"]
            let wantsInstrumental = q.titles.contains { t in markers.contains { t.lowercased().contains($0) } }
            if !wantsInstrumental, markers.contains(where: { combined.contains($0) }) {
                title = min(title, 0.3)
            }
        }
        let bonus = c.provider == "网易云" ? 0.05 : (c.provider == "QQ音乐" ? 0.03 : 0)
        let total = 0.45 * dur + 0.35 * title + 0.2 * artist + bonus
        let noTitleHint = q.titles.allSatisfy { normalize($0).isEmpty }
        let ok = (title >= 0.7 && (dur >= 0.6 || artist >= 0.8))
            || (title == 1 && dur >= 0.5)
            || (noTitleHint && dur >= 0.9)
        return MatchScore(total: total, ok: ok,
                          detail: String(format: "dur=%.2f title=%.2f artist=%.2f", dur, title, artist))
    }

    // MARK: - 内容判断

    /// 语音识别时按"唱歌"还是"说话"处理：合集、音乐分区、标题带音乐字样的按唱歌，讲解类按说话
    static func shouldSing(query: TrackQuery, info: BiliVideoInfo) -> Bool {
        if query.isSinging { return true }
        if query.isTalk { return false }
        return info.isMusicCategory || TitleParser.looksLikeMusic(info.title)
    }

    /// 缓存里的歌词还能不能用（比如只有"♪ 音乐 ♪"的 B 站字幕就不能用）
    static func isUsableCachedLyric(_ lyric: Lyric) -> Bool {
        !lyric.lines.isEmpty && (lyric.source != "B站字幕" || lyric.meaningfulLineCount >= 8)
    }

    // MARK: - 合集（一个视频多首歌）

    private static func resolveCollection(state: PlaybackState, info: BiliVideoInfo, pageItem: BiliPage,
                                          query: TrackQuery, onPartial: ((ResolveProgress) -> Void)?) async -> ResolveOutcome {
        let title = info.title
        let owner = info.owner
        let duration = Double(pageItem.duration)
        onPartial?(ResolveProgress(lyric: nil, status: "正在查找歌单里的字幕…"))
        let songs = await fetchCollectionLyrics(titles: query.songList, artist: query.artists.first)
        func build(_ segments: [ASRSegment], preset: CollectionAligner.Result? = nil) -> Lyric {
            let result = preset ?? CollectionAligner.align(transcript: segments, songs: songs)
            let source = result.placements.isEmpty ? "识别歌词" : "合集歌词"
            return Lyric(lines: result.lines, instrumental: result.lines.isEmpty, source: source, title: title, artist: owner)
        }

        do {
            // B 站的 AI 字幕对唱歌往往识别得比本机还准，而且不用等：有就先拿它来对歌。
            // 但它的接口不稳定（偶尔返回别的视频的字幕），所以必须大半首歌都能严格对上歌词才相信它。
            var segments: [ASRSegment] = []
            var result = CollectionAligner.align(transcript: [], songs: songs)
            let withLyrics = songs.indices.filter { songs[$0].lyric != nil }
            if let cc = await bestSubtitle(bvid: info.bvid, cid: pageItem.cid, title: title, artist: owner),
               cc.meaningfulLineCount >= 8 {
                let ccSegments = TranscriptCleaner.clean(cc.lines.map { ASRSegment(start: $0.start, end: $0.end, text: $0.text) })
                let ccResult = CollectionAligner.align(transcript: ccSegments, songs: songs)
                let strict = ccResult.placements.filter { $0.score >= 0.3 }.count
                AppLog.note("合集：B 站字幕 \(ccSegments.count) 段，严格对上 \(strict)/\(withLyrics.count) 首歌")
                if strict >= max(1, (withLyrics.count + 1) / 2) {
                    segments = ccSegments
                    result = ccResult
                    onPartial?(ResolveProgress(lyric: build(segments, preset: result), status: nil))
                }
            }
            let allPlaced = withLyrics.allSatisfy { i in result.placements.contains { $0.songIndex == i } }
            // B 站字幕没有或不可信：整段本机识别
            if !allPlaced, segments.isEmpty {
                segments = try await TranscriptService.shared.transcribe(
                    job: TranscriptService.Job(bvid: info.bvid, cid: pageItem.cid, duration: duration,
                                               priorityTime: state.time, singing: true),
                    onProgress: { _, _, status in onPartial?(ResolveProgress(lyric: nil, status: status)) },
                    onUpdate: { partial in
                        // 对齐要算一会儿，放到后台线程
                        DispatchQueue.global(qos: .userInitiated).async {
                            let lyric = build(partial)
                            DispatchQueue.main.async { onPartial?(ResolveProgress(lyric: lyric, status: "正在识别歌曲…")) }
                        }
                    })
                result = CollectionAligner.align(transcript: segments, songs: songs)
            }
            // 有歌没对上：它应该在前后两首之间。这段时间换几种分窗方式各识别一遍、结果合并
            // （前奏正好卡在识别窗口边界上时，模型会整段胡说），再用放宽的标准去对
            for phase in retryPhases {
                let windows = unresolvedWindows(result, songs: songs, duration: duration)
                guard !windows.isEmpty else { break }
                for window in windows {
                    onPartial?(ResolveProgress(lyric: nil, status: "正在识别《\(window.title)》…"))
                    let fresh = try await TranscriptService.shared.transcribeRange(
                        bvid: info.bvid, cid: pageItem.cid, start: window.start, end: window.end,
                        singing: true, phase: phase)
                    segments = mergeRetry(base: segments, fresh: fresh, window: window)
                }
                var relaxed: [Int: (start: Double, end: Double)] = [:]
                for w in unresolvedWindows(result, songs: songs, duration: duration) {
                    if let i = songs.firstIndex(where: { $0.title == w.title }) { relaxed[i] = (w.start, w.end) }
                }
                result = CollectionAligner.align(transcript: segments, songs: songs, hints: relaxed)
            }
            // 实在对不上文字、但明显夹在前后两首之间的歌：按位置推断
            let inferred = CollectionAligner.inferredPlacements(result, songs: songs, duration: duration)
            if !inferred.isEmpty {
                result = CollectionAligner.compose(placements: result.placements + inferred, transcript: segments, songs: songs)
            }
            onPartial?(ResolveProgress(lyric: nil, status: nil))
            WhisperEngine.shared.unloadIfIdle()
            let lyric = build(segments, preset: result)
            if lyric.lines.isEmpty {
                return ResolveOutcome(query: query, lyric: nil, note: "没有识别到字幕（歌曲部分可能没有人声）")
            }
            return ResolveOutcome(query: query, lyric: lyric, note: nil)
        } catch {
            WhisperEngine.shared.unloadIfIdle()
            let missing = (error as? ASRError)?.isModelMissing == true
            return ResolveOutcome(query: query, lyric: nil,
                                  note: missing ? LyricsResolver.modelMissingNote : "字幕生成失败：\(error.localizedDescription)",
                                  needsModel: missing)
        }
    }

    /// 换分窗方式重试时依次尝试的相位（秒）
    static let retryPhases: [Double] = {
        if let raw = ProcessInfo.processInfo.environment["BL_RETRY_PHASES"] {
            return raw.split(separator: ",").compactMap { Double($0) }
        }
        return [0, 5, 10, 15, 20, 25]
    }()

    /// 把重新识别的结果并回整段：原来的内容和新的内容都保留（重复的去掉），哪次识别出了真话就用哪个。
    static func mergeRetry(base: [ASRSegment], fresh: [ASRSegment], window: (title: String, start: Double, end: Double)) -> [ASRSegment] {
        var out = base
        for seg in fresh {
            let duplicate = base.contains { prev in
                abs(prev.start - seg.start) < 2.5 && CollectionAligner.dice(
                    CollectionAligner.bigrams(CollectionAligner.normalized(prev.text)),
                    CollectionAligner.bigrams(CollectionAligner.normalized(seg.text))) > 0.6
            }
            if !duplicate { out.append(seg) }
        }
        out.sort { $0.start < $1.start }
        return out
    }

    /// 没对上的歌大概在什么时间段：取歌单里它前一首、后一首（已对上的）之间的部分。
    /// 时间段长度要和这首歌的长度差不多，否则不做推断。
    static func unresolvedWindows(_ result: CollectionAligner.Result, songs: [CollectionSong],
                                  duration: Double) -> [(title: String, start: Double, end: Double)] {
        var windows: [(title: String, start: Double, end: Double)] = []
        for (i, song) in songs.enumerated() where !result.placements.contains(where: { $0.songIndex == i }) {
            guard let lyric = song.lyric,
                  let first = lyric.lines.first(where: { !$0.text.isEmpty }),
                  let last = lyric.lines.last(where: { !$0.text.isEmpty }) else { continue }
            let length = last.start - first.start + 20
            let before = result.placements.filter { $0.songIndex < i }.max { $0.end < $1.end }
            let after = result.placements.filter { $0.songIndex > i }.min { $0.start < $1.start }
            // 只处理"夹在中间"或紧挨着开头/结尾的歌，且时间段和歌的长度相当
            let start = before?.end ?? 0
            let end = after?.start ?? duration
            guard end - start >= length * 0.45, end - start <= length * 1.7 else { continue }
            windows.append((song.title, max(0, start - 2), min(duration, end + 2)))
        }
        return windows
    }

    /// 给歌单里的每首歌找歌词（同时最多查 3 首，避免被歌词源限流）。
    static func fetchCollectionLyrics(titles: [String], artist: String?) async -> [CollectionSong] {
        var songs: [CollectionSong] = titles.map { CollectionSong(title: $0, lyric: nil) }
        guard !titles.isEmpty else { return songs }
        let concurrency = min(3, titles.count)
        var next = 0
        await withTaskGroup(of: (Int, Lyric?).self) { group in
            func addNext() {
                guard next < titles.count else { return }
                let i = next
                next += 1
                let title = titles[i]
                group.addTask { (i, await collectionLyric(for: title, artist: artist)) }
            }
            for _ in 0..<concurrency { addNext() }
            for await (i, lyric) in group {
                songs[i].lyric = lyric
                addNext()
            }
        }
        return songs
    }

    /// 按歌名（+歌手）在歌词库里找一首歌的歌词。
    static func collectionLyric(for title: String, artist: String?) async -> Lyric? {
        let q = TrackQuery(titles: [title], artists: artist.map { [$0] } ?? [], videoDuration: 0, source: title)
        var keywords: [String] = []
        if let artist { keywords.append("\(artist) \(title)") }
        keywords.append(title)
        for keyword in keywords {
            let candidates = await searchAll(SearchQuery(keyword: keyword, title: title, artist: artist), limit: 8)
            let ranked = candidates.map { ($0, score($0, q)) }.sorted { $0.1.total > $1.1.total }
            for (candidate, s) in ranked.prefix(3) where s.ok {
                guard let lyric = try? await fetch(candidate: candidate), !lyric.lines.isEmpty else { continue }
                return lyric
            }
        }
        return nil
    }

    // MARK: - 字幕（非单曲视频）

    /// 视频没有现成歌词可匹配时：优先用 B 站字幕，没有就用本机语音识别生成。
    private static func resolveCaptions(state: PlaybackState, info: BiliVideoInfo?, pageItem: BiliPage?,
                                        query: TrackQuery,
                                        onPartial: ((ResolveProgress) -> Void)? = nil) async -> ResolveOutcome? {
        guard let info, let pageItem else { return nil }
        let title = info.title
        let owner = info.owner
        let singing = shouldSing(query: query, info: info)
        if query.instrumental { return ResolveOutcome(query: query, lyric: nil, note: query.skipReason) }
        let duration = Double(pageItem.duration)

        // B 站字幕（需要登录才有）。它经常只认出一种语言，接口偶尔还会返回别的视频的字幕，
        // 所以不能直接用：以本机识别为准，逐段和 B 站字幕核对，内容对得上的段落才采用 B 站的
        // （比如英文访谈的中文翻译比本机识别的好）。
        let cc = await bestSubtitle(bvid: info.bvid, cid: pageItem.cid, title: title, artist: owner)
        let source = singing ? "语音识别歌词" : "语音识别字幕"
        do {
            let segments = try await TranscriptService.shared.transcribe(
                job: TranscriptService.Job(bvid: info.bvid, cid: pageItem.cid, duration: duration,
                                           priorityTime: state.time, singing: singing),
                onProgress: { _, _, status in onPartial?(ResolveProgress(lyric: nil, status: status)) },
                onUpdate: { partial in
                    onPartial?(ResolveProgress(lyric: mergeVerifiedSubtitles(cc: cc, asr: partial, duration: duration,
                                                                            fallbackSource: source),
                                               status: "正在生成字幕…"))
                })
            let lyric = mergeVerifiedSubtitles(cc: cc, asr: segments, duration: duration, fallbackSource: source)
            guard !lyric.lines.isEmpty else {
                return ResolveOutcome(query: query, lyric: nil, note: "没有识别到人声内容")
            }
            return ResolveOutcome(query: query, lyric: lyric, note: nil)
        } catch {
            let missing = (error as? ASRError)?.isModelMissing == true
            return ResolveOutcome(query: query, lyric: nil,
                                  note: missing ? LyricsResolver.modelMissingNote : "字幕生成失败：\(error.localizedDescription)",
                                  needsModel: missing)
        }
    }

    /// 本机还没有语音识别模型时，歌词面板上显示的提示
    static let modelMissingNote = "需要语音识别模型（菜单栏音符图标右键可下载）"

    // MARK: - B 站字幕 × 本机识别 核对合并

    private static var lastTrustNote = ""

    /// 每一段（30 秒）里 B 站字幕和本机识别的对比数据
    struct SubtitleWindow {
        var ccChars = 0
        var asrChars = 0
        var ccGrams: Set<String> = []
        var asrGrams: Set<String> = []
        var asrLoopy = false      // 本机识别在这一段里在"说胡话"（翻来覆去同一句）
        var asrLatin = 0.0        // 本机识别输出里英文字母占比高（说明这段是外语）

        /// 两边文字的相似度（说的是不是同一段话）
        var similarity: Double { CollectionAligner.dice(ccGrams, asrGrams) }
        /// 本机识别在这一段的结果能不能用
        var asrUsable: Bool { asrChars >= 40 && !asrLoopy && asrLatin < 0.5 }
        /// 这一段能不能用来核对 B 站字幕：两边都像模像样
        var verifiable: Bool { ccChars >= 60 && asrChars >= 60 && asrUsable }
    }

    static func subtitleWindows(cc: Lyric, asr: [ASRSegment], duration: Double) -> [SubtitleWindow] {
        let window: Double = 30
        let count = max(1, Int((duration / window).rounded(.up)))
        var stats = [SubtitleWindow](repeating: SubtitleWindow(), count: count)
        func latinRatio(_ text: String) -> Double {
            let letters = Array(text).filter { $0.isLetter }
            guard !letters.isEmpty else { return 0 }
            return Double(letters.filter { $0.isASCII }.count) / Double(letters.count)
        }
        for line in cc.lines where Lyric.isMeaningfulText(line.text) {
            let w = min(count - 1, Int(max(0, line.start) / window))
            let text = CollectionAligner.normalized(line.text)
            stats[w].ccChars += text.count
            stats[w].ccGrams.formUnion(CollectionAligner.bigrams(text))
        }
        for (i, seg) in asr.enumerated() {
            let w = min(count - 1, Int(max(0, seg.start) / window))
            let text = CollectionAligner.normalized(seg.text)
            stats[w].asrChars += text.count
            stats[w].asrGrams.formUnion(CollectionAligner.bigrams(text))
            stats[w].asrLatin = max(stats[w].asrLatin, latinRatio(text))
        }
        // 循环胡话：这一段里大半句子互为近似重复
        for w in 0..<count {
            let texts = asr.filter { min(count - 1, Int(max(0, $0.start) / window)) == w }
                .map { CollectionAligner.normalized($0.text) }.filter { $0.count >= 2 }
            guard texts.count >= 3 else { continue }
            var duplicates = 0
            for (i, t) in texts.enumerated() {
                let grams = CollectionAligner.bigrams(t)
                for (j, u) in texts.enumerated() where j != i {
                    let near = (abs(t.count - u.count) <= 6 && (t.contains(u) || u.contains(t)))
                        || CollectionAligner.dice(grams, CollectionAligner.bigrams(u)) >= 0.6
                    if near { duplicates += 1; break }
                }
            }
            stats[w].asrLoopy = Double(duplicates) / Double(texts.count) >= 0.6
        }
        return stats
    }

    /// 把 B 站字幕和本机识别合成一份。规则：
    /// 1. 本机识别是基准（声音就是从这个视频下载的，内容一定对）。
    /// 2. 先找"两边都像样、文字也对得上"的段落，有至少两段（或有一段非常吻合）才认为这份 B 站字幕
    ///    确实是这个视频的（接口偶尔会返回别的视频的字幕，那种情况哪里都对不上）。
    /// 3. 确认可信之后：本机识别没做好的段落（外语、说胡话、没内容）改用 B 站的；
    ///    两边都做好的段落，内容一致且 B 站的不缺内容时用 B 站的，否则用本机的。
    static func mergeVerifiedSubtitles(cc: Lyric?, asr: [ASRSegment], duration: Double, fallbackSource: String) -> Lyric {
        let title = cc?.title ?? ""
        let artist = cc?.artist ?? ""
        let asrLines = asr.map { LyricLine(start: $0.start, end: $0.end, text: $0.text, translation: nil, words: nil) }
        guard let cc, cc.meaningfulLineCount >= 8 else {
            return Lyric(lines: asrLines, instrumental: asrLines.isEmpty, source: fallbackSource, title: title, artist: artist)
        }
        let stats = subtitleWindows(cc: cc, asr: asr, duration: duration)
        var verified = 0
        var best = 0.0
        for w in stats where w.verifiable && w.similarity >= 0.15 {
            verified += 1
            best = max(best, w.similarity)
        }
        let trusted = verified >= 2 || best >= 0.3
        let trustNote = String(format: "核对 B 站字幕：对得上的段落 %d 个（最相似 %.2f）→ %@", verified, best,
                                trusted ? "可信" : "不可信，只用本机识别")
        if trustNote != lastTrustNote { AppLog.note(trustNote); lastTrustNote = trustNote }

        // 这一段用不用 B 站字幕
        func useCC(_ w: Int) -> Bool {
            guard trusted else { return false }
            let st = stats[w]
            if st.ccChars >= 60 {
                // B 站这段内容充实：默认用它；除非本机识别和它内容一致且明显更完整
                return !(st.similarity >= 0.15 && Double(st.asrChars) >= Double(st.ccChars) * 1.5)
            }
            // B 站这段内容较少：只在本机识别没做好时才用
            return st.ccChars >= 40 && !st.asrUsable
        }
        var lines: [LyricLine] = []
        var usedCC = false
        for line in cc.lines {
            let w = min(stats.count - 1, Int(max(0, line.start) / 30))
            if useCC(w) { lines.append(line); usedCC = true }
        }
        for (i, line) in asrLines.enumerated() {
            let w = min(stats.count - 1, Int(max(0, asr[i].start) / 30))
            if !useCC(w) { lines.append(line) }
        }
        lines.sort { $0.start < $1.start }
        var result: [LyricLine] = []
        for line in lines {
            if let last = result.last, line.start < last.start + 0.05,
               CollectionAligner.normalized(line.text) == CollectionAligner.normalized(last.text) { continue }
            if let last = result.last, line.start < last.start { continue }
            result.append(line)
        }
        return Lyric(lines: result, instrumental: result.isEmpty,
                     source: usedCC ? "B站字幕+语音识别" : fallbackSource, title: title, artist: artist)
    }

    /// 在所有字幕轨道里挑内容最多的中文轨道（UP 主上传的优先于 AI 生成的）。
    static func bestSubtitle(bvid: String, cid: Int, title: String, artist: String) async -> Lyric? {
        // 测试用：环境变量 BL_CCFILE 指定一份字幕文件代替 B 站接口
        if let path = ProcessInfo.processInfo.environment["BL_CCFILE"],
           let lines = try? JSONDecoder().decode([LyricLine].self, from: Data(contentsOf: URL(fileURLWithPath: path))) {
            return Lyric(lines: lines, instrumental: false, source: "B站字幕", title: title, artist: artist)
        }
        let all = (try? await BiliAPI.subtitles(bvid: bvid, cid: cid)) ?? []
        // 只要中文轨道（zh / zh-CN 是 UP 主上传的，ai-zh 是 B 站 AI 生成的；ai-en、ai-ja 是外文翻译，不要）
        let list = all.filter { $0.lan.hasPrefix("zh") || $0.lan.hasPrefix("ai-zh") }
        let ordered = list.sorted { a, b in
            func rank(_ s: BiliSubtitle) -> Int {
                if s.lan.hasPrefix("zh") { return 0 }
                return 1
            }
            return rank(a) < rank(b)
        }
        AppLog.note("字幕轨道：\(all.map { "\($0.lan)" }.joined(separator: ","))；中文轨道 \(ordered.count) 个")
        var best: Lyric? = nil
        for sub in ordered.prefix(3) {
            let body = (try? await BiliAPI.subtitleBody(sub)) ?? []
            let lyric = LRCParser.parseSubtitleBody(body, source: "B站字幕", title: title, artist: artist)
            AppLog.note("字幕轨道 \(sub.lan)：\(lyric.lines.count) 行，有效 \(lyric.meaningfulLineCount) 行")
            if (lyric.meaningfulLineCount) > (best?.meaningfulLineCount ?? 0) { best = lyric }
            if let b = best, b.meaningfulLineCount >= 8 { break }
        }
        return best
    }

    /// 每 30 秒检查一段：字幕内容太少（甚至没有）的时间段。
    /// B 站的 AI 字幕经常只认出一种语言，另一种语言的部分几乎是空的。
    static func subtitleGaps(in lyric: Lyric, duration: Double, singing: Bool) -> [(start: Double, end: Double)] {
        // 唱歌的字幕每行字少、间隔长，标准放宽
        let minChars = singing ? 25 : 60
        let window: Double = 30
        let meaningful = lyric.lines.filter { Lyric.isMeaningfulText($0.text) }
        func charCount(_ from: Double, _ to: Double) -> Int {
            meaningful.filter { $0.start >= from && $0.start < to }
                .reduce(0) { $0 + CollectionAligner.normalized($1.text).count }
        }
        var gaps: [(start: Double, end: Double)] = []
        var open: Double? = nil
        var t: Double = 0
        while t < duration {
            let weak = charCount(t, t + window) < minChars
            if weak, open == nil { open = t }
            if !weak, let o = open { gaps.append((o, t)); open = nil }
            t += window
        }
        if let o = open { gaps.append((o, duration)) }
        // 只有几秒的小空档（停顿、转场）不算
        return gaps.filter { $0.end - $0.start >= 25 }
    }



}

// MARK: - 本地缓存与用户设置

struct StoredTrack: Codable {
    var key: String
    var query: TrackQuery
    var lyric: Lyric?
    var note: String?
    var savedAt: Date
}

final class LyricsStore {
    static let shared = LyricsStore()

    private let dir: URL
    private let defaults = UserDefaults.standard

    init(directory: URL? = nil) {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        dir = directory ?? base.appendingPathComponent("BiliLyrics", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func fileURL(_ key: String) -> URL {
        let safe = key.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "_" }.joined()
        return dir.appendingPathComponent("track_\(safe.prefix(120)).json")
    }

    func loadTrack(key: String) -> StoredTrack? {
        let url = fileURL(key)
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let track = try? JSONDecoder().decode(StoredTrack.self, from: data) else { return nil }
        // 缓存 30 天
        if Date().timeIntervalSince(track.savedAt) > 30 * 86400 { return nil }
        return track
    }

    func removeTrack(key: String) {
        try? FileManager.default.removeItem(at: fileURL(key))
    }

    func saveTrack(_ track: StoredTrack) {
        if let data = try? JSONEncoder().encode(track) {
            try? data.write(to: fileURL(track.key), options: .atomic)
        }
    }

    func override(for key: String) -> LyricCandidate? {
        let all = defaults.dictionary(forKey: "lyricOverrides") as? [String: Data] ?? [:]
        guard let data = all[key] else { return nil }
        return try? JSONDecoder().decode(LyricCandidate.self, from: data)
    }

    func setOverride(_ candidate: LyricCandidate?, for key: String) {
        var all = defaults.dictionary(forKey: "lyricOverrides") as? [String: Data] ?? [:]
        if let c = candidate, let data = try? JSONEncoder().encode(c) {
            all[key] = data
        } else {
            all[key] = nil
        }
        defaults.set(all, forKey: "lyricOverrides")
    }

    func offset(for key: String) -> Double {
        (defaults.dictionary(forKey: "lyricOffsets") as? [String: Double])?[key] ?? 0
    }

    func setOffset(_ value: Double, for key: String) {
        var all = defaults.dictionary(forKey: "lyricOffsets") as? [String: Double] ?? [:]
        all[key] = value
        defaults.set(all, forKey: "lyricOffsets")
    }
}
