import Foundation

/// 从视频标题推断"歌名 / 歌手"，并生成搜索关键词。
struct TrackQuery: Codable, Equatable {
    /// 可能的歌名（按可能性排序）
    var titles: [String] = []
    /// 可能的歌手（按可能性排序）
    var artists: [String] = []
    /// 搜索关键词（按优先级）
    var queries: [String] = []
    /// 界面上显示的名字，如 "成都 - 赵雷"
    var displayName: String = ""
    /// 不需要（按整首）搜索歌词的原因（合集、纯音乐、长视频等）
    var skipReason: String? = nil
    /// 用于匹配打分的时长（秒）
    var videoDuration: Double = 0
    /// 推断依据（视频标题或分P名）
    var source: String = ""
    /// 标题里列出的歌单：一个视频里有多首歌时非空（《歌名》《歌名》…）
    var songList: [String] = []
    /// 纯音乐/伴奏，没有人声
    var instrumental = false
    /// 唱歌类内容（合集、串烧等）：语音识别时按唱歌处理
    var isSinging = false
    /// 讲解/谈话类视频（科普、教程、访谈等）：不找歌词，直接生成字幕
    var isTalk = false

    /// 一个视频里有多首歌（标题里带歌单）
    var isCollection: Bool { !songList.isEmpty }

    init() {}

    init(titles: [String] = [], artists: [String] = [], queries: [String] = [], displayName: String = "",
         skipReason: String? = nil, videoDuration: Double = 0, source: String = "",
         songList: [String] = [], instrumental: Bool = false, isSinging: Bool = false, isTalk: Bool = false) {
        self.isTalk = isTalk
        self.titles = titles
        self.artists = artists
        self.queries = queries
        self.displayName = displayName
        self.skipReason = skipReason
        self.videoDuration = videoDuration
        self.source = source
        self.songList = songList
        self.instrumental = instrumental
        self.isSinging = isSinging
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        titles = try c.decodeIfPresent([String].self, forKey: .titles) ?? []
        artists = try c.decodeIfPresent([String].self, forKey: .artists) ?? []
        queries = try c.decodeIfPresent([String].self, forKey: .queries) ?? []
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        skipReason = try c.decodeIfPresent(String.self, forKey: .skipReason)
        videoDuration = try c.decodeIfPresent(Double.self, forKey: .videoDuration) ?? 0
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        songList = try c.decodeIfPresent([String].self, forKey: .songList) ?? []
        instrumental = try c.decodeIfPresent(Bool.self, forKey: .instrumental) ?? false
        isSinging = try c.decodeIfPresent(Bool.self, forKey: .isSinging) ?? false
        isTalk = try c.decodeIfPresent(Bool.self, forKey: .isTalk) ?? false
    }
}

enum TitleParser {
    private static let bracketRegex = try! NSRegularExpression(pattern: "[【\\[（(]([^【\\[（(】\\]）)]*)[】\\]）)]")
    private static let bookTitleRegex = try! NSRegularExpression(pattern: "《([^《》]+)》")
    private static let separatorRegex = try! NSRegularExpression(
        pattern: "\\s+-\\s+|—|–|\\s*[|丨]\\s*|\\s+_\\s+|(?<=[\\u4e00-\\u9fa5])\\s*-\\s*(?=[\\u4e00-\\u9fa5])")
    private static let leadingIndexRegex = try! NSRegularExpression(
        pattern: "^\\s*(?:P|p)?\\d{1,3}(?:\\s*[.、．:：\\-—)）]|\\s+)\\s*")
    private static let genericIndexRegex = try! NSRegularExpression(
        pattern: "^(?:第\\s*\\d+\\s*(?:集|期|首|P|p|话)|P\\d+|\\d+)$", options: [])
    private static let parenVersionRegex = try! NSRegularExpression(pattern: "\\s*[（(]([^（）()]*)[）)]")
    private static let nameLeadRegex = try! NSRegularExpression(pattern: "^\\s*([\\u4e00-\\u9fa5A-Za-z][\\u4e00-\\u9fa5A-Za-z .·・]{0,24})")
    private static let cjkRegex = try! NSRegularExpression(pattern: "[\\u4e00-\\u9fa5]")
    private static let letterRegex = try! NSRegularExpression(pattern: "[A-Za-z]")
    private static let nonAlnumRegex = try! NSRegularExpression(pattern: "[^\\p{L}\\p{N}]+", options: [])
    private static let genericEpisodeRegex = try! NSRegularExpression(
        pattern: "^(?:第|EP|Ep|ep|Track|track|Chapter|chapter|Part|part|Vol|vol)", options: [])

    private static let noiseWords = [
        "4k", "8k", "1080p", "1080", "720p", "720", "60fps", "120fps", "mv", "m/v", "official", "官方", "官方版",
        "高清", "超清", "超高清", "蓝光", "杜比", "hdr", "hi-res", "hires", "无损", "flac", "动态歌词", "滚动歌词",
        "歌词版", "歌词", "lyrics", "lyric", "hd", "fhd", "修复", "ai修复", "完整版", "无水印", "纯享版", "纯享",
        "高音质", "tv版", "已校准", "双语", "中字", "cc", "字幕", "修复版", "正式版", "网络版", "现场版", "live版",
    ]
    private static let collectionWords = [
        "合集", "歌单", "串烧", "盘点", "榜单", "top", "全集", "连播", "medley", "歌集", "歌曲集", "playlist",
        "歌曲大全", "合辑", "精选辑", "联唱", "循环", "小时", "分钟", "不间断", "continuous", "mix", "full album",
    ]
    private static let instrumentalWords = [
        "纯音乐", "钢琴曲", "轻音乐", "白噪音", "asmr", "lofi", "伴奏", "无人声", "karaoke", "八音盒", "翻唱纯音乐",
        "instrumental", "piano version", "accompaniment", "backing track", "小提琴曲", "吉他独奏", "古琴曲",
    ]
    private static let collectionArtistStop = [
        "首", "歌曲", "金曲", "合集", "歌单", "精选", "作品", "经典", "情歌", "老歌", "大全", "全辑", "的歌",
    ]
    private static let genericArtistWords = [
        "怀旧", "经典", "华语", "欧美", "粤语", "老歌", "金曲", "热歌", "流行", "治愈", "伤感", "抖音", "网红",
        "热门", "歌曲", "音乐", "歌单", "合集", "盘点", "中文", "英文", "日文", "韩文", "推荐", "必听", "神曲",
    ]
    private static let siteSuffixes = ["_哔哩哔哩_bilibili", "-哔哩哔哩", "哔哩哔哩", "_bilibili", " - bilibili"]

    // MARK: - 入口

    static func make(videoTitle: String, owner: String?, partName: String?, isMultiPart: Bool, duration: Double) -> TrackQuery {
        if isMultiPart, let part = partName, !part.isEmpty {
            var q = parseSingle(part, duration: duration)
            let artist = extractCollectionArtist(videoTitle)
            if let artist { q.artists = [artist] + q.artists }
            if q.titles.isEmpty || isGenericName(q.titles[0]) {
                let fallback = parseSingle(videoTitle, duration: duration)
                return TrackQuery(titles: fallback.titles, artists: ([artist].compactMap { $0 }) + fallback.artists,
                                  queries: fallback.queries, displayName: videoTitle,
                                  skipReason: fallback.skipReason ?? "分P名称不是歌名，无法自动匹配字幕",
                                  videoDuration: duration, source: part)
            }
            let song = q.titles[0]
            q.queries = buildQueries(titles: [song], artists: q.artists, raw: videoTitle)
            q.displayName = q.artists.first.map { "\(song) - \($0)" } ?? song
            q.source = part
            q.videoDuration = duration
            return q
        }
        var q = parseSingle(videoTitle, duration: duration)
        if q.artists.isEmpty, let owner, !owner.isEmpty, !isGenericArtist(owner) {
            // UP 主通常不是歌手，仅在没有任何歌手线索时作为低优先级线索
            q.artists = [owner]
        }
        q.videoDuration = duration
        return q
    }

    static func makeFromPageTitle(_ pageTitle: String, duration: Double) -> TrackQuery {
        var q = parseSingle(pageTitle, duration: duration)
        q.videoDuration = duration
        return q
    }

    /// 用户手动搜索时的默认关键词。
    static func manualSearchKeyword(for q: TrackQuery) -> String {
        if let first = q.queries.first, !first.isEmpty { return first }
        if let t = q.titles.first { return t }
        return q.source
    }

    // MARK: - 单个标题解析

    static func parseSingle(_ raw: String, duration: Double) -> TrackQuery {
        let (text, hints) = stripNoise(raw)
        var titles: [String] = []
        var artists: [String] = hints
        var skip: String? = nil

        let lower = text.lowercased()
        var instrumental = false
        var singing = false
        var talk = false
        let songTitles = songList(from: text)
        if instrumentalWords.contains(where: { lower.contains($0) }) {
            skip = "这看起来是纯音乐/伴奏视频，没有可显示的字幕"
            instrumental = true
        } else if songTitles.count >= 2 {
            // 一个视频里有多首歌：先识别出每首歌的位置，再逐首匹配歌词
            singing = true
        } else if duration > 900 && collectionWords.contains(where: { lower.contains($0) }) {
            skip = "这是多首歌曲的合集视频，无法按整首匹配字幕"
            singing = true
        } else if duration > 1800 {
            skip = "视频时长超过 30 分钟，无法按整首歌曲匹配字幕"
        } else if looksLikeTalk(text) {
            // 讲解、科普、访谈这类视频：不找歌词，直接生成字幕
            skip = "这是讲解/谈话类视频，自动生成字幕"
            talk = true
        }

        let ns = text as NSString
        let books = bookTitleRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        if let first = books.first {
            titles.append(cleanWhitespace(ns.substring(with: first.range(at: 1))))
            let before = ns.substring(to: first.range.location)
            if let a = leadName(from: before) { artists.append(a) }
        } else if songTitles.count >= 2, artists.isEmpty {
            // "周杰伦经典歌单：晴天、七里香、稻香" → 冒号前面的是歌手
            if let head = text.split(whereSeparator: { $0 == ":" || $0 == "：" }).first {
                var name = String(head).lowercased()
                for w in (collectionWords + genericArtistWords).sorted(by: { $0.count > $1.count }) {
                    name = name.replacingOccurrences(of: w, with: "")
                }
                name = cleanWhitespace(name)
                if (2...12).contains(name.count), !isGenericArtist(name) { artists.append(name) }
            }
        } else if !hints.isEmpty {
            let rest = cleanWhitespace(text)
            if !rest.isEmpty { titles.append(rest) }
        } else {
            let parts = split(text, by: separatorRegex).map { cleanWhitespace($0) }.filter { !$0.isEmpty }
            if parts.count >= 2 {
                // 常见顺序是 "歌手 - 歌名"，但也可能是 "歌名 - 歌手"，两者都作为候选
                titles.append(parts[1])
                titles.append(parts[0])
                artists.append(parts[0])
                artists.append(parts[1])
            } else if !text.isEmpty {
                titles.append(text)
            }
        }

        // 带版本后缀的歌名：额外生成去掉括号的版本用于匹配
        var expanded: [String] = []
        for t in titles {
            expanded.append(t)
            let core = cleanWhitespace(parenVersionRegex.stringByReplacingMatches(
                in: t, range: NSRange(t.startIndex..., in: t), withTemplate: ""))
            if core.count >= 1 && core != t && !expanded.contains(core) { expanded.append(core) }
        }
        titles = expanded
        titles.removeAll { $0.isEmpty || isGenericName($0) }
        artists = artists.filter { !$0.isEmpty && !isGenericName($0) }

        var display = titles.first ?? cleanWhitespace(text)
        if let a = artists.first, !titles.isEmpty { display = "\(titles[0]) - \(a)" }
        if !songTitles.isEmpty { display = cleanWhitespace(text) }
        let queries = buildQueries(titles: titles, artists: artists, raw: cleanWhitespace(text))
        return TrackQuery(titles: titles, artists: artists, queries: queries, displayName: display,
                          skipReason: skip, videoDuration: duration, source: cleanWhitespace(text),
                          songList: songTitles, instrumental: instrumental, isSinging: singing, isTalk: talk)
    }

    // MARK: - 是不是讲解类视频

    private static let talkRegex = try! NSRegularExpression(
        pattern: "看懂|解析|讲解|科普|教程|测评|评测|访谈|演讲|纪录片|解说|聊聊|谈谈|为什么|是什么|怎么做|第\\d+期|一期|这期|本期|播客|讲座|公开课|课程|开箱|上手|吐槽|实验|[Vv]log|日记|番剧|电视剧|电影|动画|直播回放|复盘|总结|避坑|指南|新手|入门|教学|访谈|对话|采访",
        options: [])
    private static let musicWordRegex = try! NSRegularExpression(
        pattern: "演唱会|歌曲|歌单|专辑|翻唱|弹唱|纯音乐|伴奏|新歌|单曲|主题曲|片尾曲|片头曲|插曲|歌词|[Ll]ive|MV|[Mm]v|\\bO[Ps][Tt]\\b|[Rr]emix|\\bDJ\\b")

    /// 标题像讲解/谈话类视频（且没有任何音乐字样）
    static func looksLikeTalk(_ title: String) -> Bool {
        let range = NSRange(title.startIndex..., in: title)
        guard talkRegex.firstMatch(in: title, range: range) != nil else { return false }
        return musicWordRegex.firstMatch(in: title, range: range) == nil
    }

    /// 标题里有没有音乐相关的字样
    static func looksLikeMusic(_ title: String) -> Bool {
        musicWordRegex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) != nil
    }

    // MARK: - 歌单

    /// 从标题里找出列出的歌名：《我们的歌》《心跳》…（至少两个），或 "晴天、七里香、稻香" 这种顿号列表。
    static func songList(from raw: String) -> [String] {
        let ns = raw as NSString
        let books = bookTitleRegex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
            .map { cleanWhitespace(ns.substring(with: $0.range(at: 1))) }
            .filter { !$0.isEmpty }
        if books.count >= 2 { return books }
        // 顿号 / 斜杠 / 加号分隔的歌名列表：必须带"合集、歌单"等字样，且每段像歌名（2~12 个字）
        guard collectionWords.contains(where: { raw.lowercased().contains($0) }) else { return [] }
        guard let parts = try? NSRegularExpression(pattern: "\\s*[、/／+＋‖|｜]\\s*") else { return [] }
        let items = split(raw, by: parts).map { cleanWhitespace($0) }.filter { !$0.isEmpty }
        guard items.count >= 3 else { return [] }
        let names = items.map { item -> String in
            // 去掉开头"歌单："之类的引导语
            var t = item
            if let r = t.range(of: "[:：]", options: .regularExpression) { t = String(t[r.upperBound...]) }
            return cleanWhitespace(t)
        }
        let valid = names.filter { (2...12).contains($0.count) && !$0.contains(where: { $0.isNumber && !$0.isLetter }) }
        return valid.count >= 3 ? valid : []
    }

    // MARK: - 合集类多P视频：从主标题里找歌手

    static func extractCollectionArtist(_ title: String) -> String? {
        let ns = title as NSString
        var candidates: [String] = []
        for m in bracketRegex.matches(in: title, range: NSRange(location: 0, length: ns.length)) {
            candidates.append(ns.substring(with: m.range(at: 1)))
        }
        candidates.append(title)
        for c in candidates {
            guard let m = nameLeadRegex.firstMatch(in: c, range: NSRange(c.startIndex..., in: c)) else { continue }
            var name = String(c[Range(m.range(at: 1), in: c)!])
            for stop in collectionArtistStop {
                if let r = name.range(of: stop) {
                    name = String(name[..<r.lowerBound])
                    break
                }
            }
            if let r = name.range(of: #"\d"#, options: .regularExpression) {
                name = String(name[..<r.lowerBound])
            }
            name = cleanWhitespace(name).trimmingCharacters(in: CharacterSet(charactersIn: "的·:：-—"))
            if name.count < 2 || name.count > 20 { continue }
            if cjkRegex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) == nil,
               letterRegex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) == nil { continue }
            if isGenericArtist(name) { continue }
            return name
        }
        return nil
    }

    static func isGenericArtist(_ s: String) -> Bool {
        genericArtistWords.contains { s.contains($0) }
    }

    // MARK: - 工具

    private static func split(_ text: String, by regex: NSRegularExpression) -> [String] {
        let ns = text as NSString
        var parts: [String] = []
        var loc = 0
        for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            parts.append(ns.substring(with: NSRange(location: loc, length: m.range.location - loc)))
            loc = NSMaxRange(m.range)
        }
        parts.append(ns.substring(from: loc))
        return parts
    }

    private static func buildQueries(titles: [String], artists: [String], raw: String) -> [String] {
        var out: [String] = []
        func add(_ s: String) {
            let c = cleanWhitespace(s)
            if !c.isEmpty && !out.contains(c) { out.append(c) }
        }
        let title = titles.first ?? ""
        let artist = artists.first ?? ""
        if !title.isEmpty && !artist.isEmpty { add("\(artist) \(title)") }
        if !title.isEmpty { add(title) }
        if !title.isEmpty && artists.count > 1,
           LyricsResolver.normalize(artists[1]) != LyricsResolver.normalize(title) {
            add("\(artists[1]) \(title)")
        }
        if !title.isEmpty && !artist.isEmpty { add("\(title) \(artist)") }
        add(raw)
        return out
    }

    private static func stripNoise(_ raw: String) -> (String, [String]) {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in siteSuffixes where t.hasSuffix(suffix) { t.removeLast(suffix.count) }
        var hints: [String] = []
        let ns = t as NSString
        var result = ""
        var loc = 0
        for m in bracketRegex.matches(in: t, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: loc, length: m.range.location - loc))
            let inner = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let kind = ns.substring(with: NSRange(location: m.range.location, length: 1))
            if inner.isEmpty || isNoiseTag(inner) {
                // 丢弃
            } else if kind == "【" && looksLikeName(inner) && !isGenericArtist(inner) {
                hints.append(inner)
            } else {
                result += ns.substring(with: m.range)
            }
            loc = NSMaxRange(m.range)
        }
        result += ns.substring(from: loc)
        result = leadingIndexRegex.stringByReplacingMatches(
            in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "")
        return (cleanWhitespace(result), hints)
    }

    private static func isNoiseTag(_ inner: String) -> Bool {
        var s = inner.lowercased()
        for w in noiseWords.sorted(by: { $0.count > $1.count }) {
            s = s.replacingOccurrences(of: w, with: "")
        }
        s = nonAlnumRegex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        // 剩下的只有数字（分辨率、帧率等）或什么都不剩，就是标签
        if s.isEmpty { return true }
        return s.allSatisfy { $0.isNumber }
    }

    private static func looksLikeName(_ inner: String) -> Bool {
        let count = inner.count
        guard count >= 2 && count <= 16 else { return false }
        if collectionWords.contains(where: { inner.lowercased().contains($0) }) { return false }
        if cjkRegex.firstMatch(in: inner, range: NSRange(inner.startIndex..., in: inner)) != nil { return true }
        return letterRegex.firstMatch(in: inner, range: NSRange(inner.startIndex..., in: inner)) != nil
    }

    private static func leadName(from s: String) -> String? {
        let cleaned = cleanWhitespace(s)
        guard !cleaned.isEmpty else { return nil }
        guard let m = nameLeadRegex.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)) else { return nil }
        var name = String(cleaned[Range(m.range(at: 1), in: cleaned)!])
        if let r = name.range(of: #"\d"#, options: .regularExpression) { name = String(name[..<r.lowerBound]) }
        name = name.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "的·:：-—")))
        guard name.count >= 2, name.count <= 20, !isGenericName(name) else { return nil }
        // "精选歌单合集《…》《…》"：书名号前面的一长串不是歌手
        if collectionWords.contains(where: { name.lowercased().contains($0) }) || isGenericArtist(name) { return nil }
        return name
    }

    private static func isGenericName(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return true }
        if genericIndexRegex.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil { return true }
        if genericEpisodeRegex.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil,
           t.count <= 8 { return true }
        if let plain = try? NSRegularExpression(pattern: "^\\s*(?:P|p)?\\d{1,3}\\s*$"),
           plain.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil { return true }
        return false
    }

    static func cleanWhitespace(_ s: String) -> String {
        s.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }
}
