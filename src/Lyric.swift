import Foundation

struct LyricWord: Codable, Equatable {
    var start: Double
    var end: Double
    var text: String
}

struct LyricLine: Codable, Equatable {
    var start: Double
    var end: Double
    var text: String
    var translation: String?
    var words: [LyricWord]?
}

/// 一首歌的完整歌词（带时间轴）。
struct Lyric: Codable, Equatable {
    var lines: [LyricLine]
    var instrumental: Bool
    var source: String
    var title: String
    var artist: String

    /// 时间点 t 对应的歌词行下标（最后一行 start <= t）；没有歌词返回 nil。
    func index(at t: Double) -> Int? {
        guard !lines.isEmpty else { return nil }
        if t < lines[0].start { return nil }
        var lo = 0
        var hi = lines.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if lines[mid].start <= t { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    /// 把繁体歌词转换成简体（用于 LRCLIB 等以繁体为主的来源）。
    func convertingToSimplified() -> Lyric {
        let transform = StringTransform("Hant-Hans")
        var copy = self
        copy.lines = lines.map { line in
            var l = line
            l.text = l.text.applyingTransform(transform, reverse: false) ?? l.text
            l.translation = l.translation.map { $0.applyingTransform(transform, reverse: false) ?? $0 }
            return l
        }
        return copy
    }

    /// 去掉开头 1.5 秒内"歌名 - 歌手"之类的标题行（很多 LRC 第一行是标题）。
    func removingHeaderLines(title: String, artist: String) -> Lyric {
        guard let first = lines.first, first.start < 1.5, !first.text.isEmpty else { return self }
        let norm = { (s: String) -> String in
            s.unicodeScalars.filter { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) }
                .map(String.init).joined().lowercased()
        }
        let text = norm(first.text)
        let t = norm(title), a = norm(artist)
        var isHeader = false
        if !t.isEmpty && text.contains(t) && (a.isEmpty || text.contains(a)) { isHeader = true }
        if !a.isEmpty && text == a { isHeader = true }
        guard isHeader else { return self }
        var copy = self
        copy.lines.removeFirst()
        return copy
    }

    /// 下标 i 之后第一行有文字的歌词。
    func nextTextIndex(after i: Int) -> Int? {
        var j = i + 1
        while j < lines.count {
            if !lines[j].text.isEmpty { return j }
            j += 1
        }
        return nil
    }
}

extension Lyric {
    /// 由语音识别或字幕生成的文字（没有逐字时间）。
    var isGenerated: Bool {
        source.hasPrefix("语音识别") || source.hasPrefix("B站字幕")
    }

    private static let soundMarkerRegex = try! NSRegularExpression(
        pattern: "^[\\s♪♫♬★☆~～\\[\\]【】()（）]*"
            + "(?:音乐|歌声|旋律|掌声|笑声|欢呼声|音效|歌曲|BGM|Music|Applause|Laughter|Cheering|Sing|Singing)"
            + "[\\s♪♫♬★☆~～\\[\\]【】()（）]*$",
        options: [.caseInsensitive])

    /// 这一行有实际内容（不是空行，也不是"♪ 音乐 ♪"这类声音标记）
    static func isMeaningfulText(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        if soundMarkerRegex.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil { return false }
        let alnum = t.unicodeScalars.filter { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) }.count
        return alnum >= 2
    }

    /// 有实际内容的行数：用来判断一份字幕值不值得用
    var meaningfulLineCount: Int { lines.filter { Lyric.isMeaningfulText($0.text) }.count }
}

/// 解析 LRC 格式歌词（支持多时间标签、逐字时间标签、翻译、offset）。
enum LRCParser {
    private static let timestampRegex = try! NSRegularExpression(
        pattern: "\\[(\\d{1,3}):(\\d{1,2})(?:[.:](\\d{1,3}))?\\]")
    private static let wordTagRegex = try! NSRegularExpression(
        pattern: "<(\\d{1,3}):(\\d{1,2})(?:[.:](\\d{1,3}))?>")
    private static let metaRegex = try! NSRegularExpression(
        pattern: "^\\s*\\[([a-zA-Z_]+):(.*)\\]\\s*$", options: [.anchorsMatchLines])
    private static let leadingJunkRegex = try! NSRegularExpression(pattern: "^\\s[*#_=~\\-]+\\s*")
    private static let creditRegex: NSRegularExpression = {
        let keywords = [
            "作词", "作曲", "编曲", "監製", "监制", "制作人", "製作人", "出品", "发行", "發行",
            "母带", "母帶", "封面", "混音", "录音", "錄音", "和声", "和聲", "吉他", "贝斯", "貝斯",
            "键盘", "鍵盤", "钢琴", "鋼琴", "弦乐", "口琴", "二胡", "琵琶", "手风琴", "打击乐",
            "企划", "统筹", "藝人", "艺人", "工作室", "制作", "製作", "工程设计", "视觉", "词", "曲", "詞",
            "箱琴", "电琴", "midi", "童声", "和音", "人声", "配唱", "曼陀林", "班卓", "踏板", "打击", "弦乐编写",
            "trumpet", "sax", "cello", "violin", "organ", "synth", "programming", "programmed", "brass",
            "鼓", "字幕", "歌词", "编辑", "校对", "翻译", "时间", "op", "sp", "isrc", "studio",
            "produced", "production", "written", "composed", "arranged", "mixed", "mixer", "mixing",
            "mastered", "mastering", "master", "recorded", "recording", "engineer", "guitar", "bass",
            "drums", "drum", "keyboards", "keyboard", "piano", "strings", "vocal", "vocals", "label",
            "executive", "director", "edit", "editor", "design", "photograph", "stylist", "hair",
            "makeup", "management", "agent", "special", "thanks", "℗", "©", "⚠", "※", "『", "「",
        ]
        let escaped = keywords.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        return try! NSRegularExpression(pattern: "^\\s*(?:" + escaped + ")\\s*[:：]", options: [.caseInsensitive])
    }()

    private struct Entry {
        var start: Double
        var text: String
        var words: [LyricWord]?
    }

    /// 解析 LRC 文本。translation 为可选的翻译 LRC（时间轴与原文基本一致）。
    static func parse(_ text: String, translation transText: String? = nil, source: String,
                      title: String = "", artist: String = "", instrumental: Bool = false) -> Lyric {
        let offset = metaOffset(text)
        var entries: [Entry] = []
        for (start, content) in timestampedEntries(text) {
            let (plain, words) = parseWordTags(content)
            let cleaned = cleanText(plain)
            guard !isCreditLine(cleaned) else { continue }
            entries.append(Entry(start: max(0, start - offset), text: cleaned, words: words))
        }
        entries = removingLabelCredits(entries)

        entries.sort { $0.start < $1.start }
        var merged: [Entry] = []
        for e in entries {
            if let last = merged.last, abs(last.start - e.start) < 0.02 {
                if last.text.isEmpty && !e.text.isEmpty {
                    merged[merged.count - 1] = e
                }
                continue
            }
            merged.append(e)
        }

        // 翻译：找时间点最接近的翻译行
        var translations: [(Double, String)] = []
        if let t = transText, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            for (start, content) in timestampedEntries(t) {
                let c = cleanText(content)
                if !c.isEmpty && !isCreditLine(c) { translations.append((start - offset, c)) }
            }
            translations.sort { $0.0 < $1.0 }
        }

        var lines: [LyricLine] = []
        for (i, e) in merged.enumerated() {
            var end = i + 1 < merged.count ? merged[i + 1].start : e.start + 8
            if end < e.start { end = e.start }
            var wordItems: [LyricWord]? = nil
            if let ws = e.words, !ws.isEmpty {
                wordItems = ws.enumerated().map { idx, w in
                    var we = idx + 1 < ws.count ? ws[idx + 1].start : end
                    if we <= w.start { we = w.start + 0.3 }
                    if we > end { we = end }
                    return LyricWord(start: w.start, end: we, text: w.text)
                }
            }
            var trans: String? = nil
            if !translations.isEmpty && !e.text.isEmpty {
                var best: (Double, String)? = nil
                var bestDelta = 0.75
                for tr in translations where abs(tr.0 - e.start) < bestDelta {
                    bestDelta = abs(tr.0 - e.start)
                    best = tr
                }
                if let b = best { trans = b.1 }
            }
            lines.append(LyricLine(start: e.start, end: end, text: e.text, translation: trans, words: wordItems))
        }
        // 去掉结尾的空白行
        if let lastText = lines.lastIndex(where: { !$0.text.isEmpty }) {
            lines.removeSubrange((lastText + 1)...)
        }
        // 去掉开头连续的空白行
        if let firstText = lines.firstIndex(where: { !$0.text.isEmpty }) {
            lines.removeFirst(firstText)
        } else {
            lines = []
        }
        return Lyric(lines: lines, instrumental: instrumental || lines.isEmpty,
                     source: source, title: title, artist: artist)
    }

    /// 把 B 站 CC 字幕的 JSON（body: [{from,to,content}]）转换成歌词。
    static func parseSubtitleBody(_ body: [JSON], source: String, title: String, artist: String) -> Lyric {
        var lines: [LyricLine] = []
        for item in body {
            let from = item["from"].doubleValue
            let to = item["to"].doubleValue
            let text = cleanText(item["content"].stringValue)
            guard !text.isEmpty || !lines.isEmpty else { continue }
            lines.append(LyricLine(start: from, end: max(to, from + 0.2), text: text, translation: nil, words: nil))
        }
        lines.sort { $0.start < $1.start }
        return Lyric(lines: lines, instrumental: lines.isEmpty, source: source, title: title, artist: artist)
    }

    // MARK: - Private

    private static func timeValue(_ m: NSTextCheckingResult, _ ns: NSString) -> Double {
        let min = Double(ns.substring(with: m.range(at: 1))) ?? 0
        let sec = Double(ns.substring(with: m.range(at: 2))) ?? 0
        var frac = 0.0
        if m.range(at: 3).location != NSNotFound && m.range(at: 3).length > 0 {
            frac = Double("0." + ns.substring(with: m.range(at: 3))) ?? 0
        }
        return min * 60 + sec + frac
    }

    /// 把文本拆成 [(时间点, 内容)]；一行多个时间标签会展开成多条。
    private static func timestampedEntries(_ text: String) -> [(Double, String)] {
        var result: [(Double, String)] = []
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for raw in normalized.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let ns = line as NSString
            let matches = timestampRegex.matches(in: line, range: NSRange(location: 0, length: ns.length))
            guard let first = matches.first else { continue }
            // 时间标签必须位于行首
            let prefix = ns.substring(to: first.range.location)
            if !prefix.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            var lastEnd = first.range.location
            for m in matches {
                let between = ns.substring(with: NSRange(location: lastEnd, length: m.range.location - lastEnd))
                if !between.trimmingCharacters(in: .whitespaces).isEmpty { break }
                result.append((timeValue(m, ns), ns.substring(from: NSMaxRange(m.range))))
                lastEnd = NSMaxRange(m.range)
            }
        }
        return result
    }

    private static func metaOffset(_ text: String) -> Double {
        let ns = text as NSString
        guard let m = metaRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return 0 }
        let key = ns.substring(with: m.range(at: 1)).lowercased()
        guard key == "offset" else { return 0 }
        let value = ns.substring(with: m.range(at: 2)).replacingOccurrences(of: "+", with: "")
        return (Double(value.trimmingCharacters(in: .whitespaces)) ?? 0) / 1000.0
    }

    /// 解析逐字时间标签 <mm:ss.xx>：标签后面的文字属于该标签。
    static func parseWordTags(_ content: String) -> (String, [LyricWord]?) {
        guard content.contains("<") else { return (content, nil) }
        let ns = content as NSString
        let matches = wordTagRegex.matches(in: content, range: NSRange(location: 0, length: ns.length))
        guard let first = matches.first, first.range.location == 0 else { return (content, nil) }
        var plain = ns.substring(to: first.range.location)
        var words: [LyricWord] = []
        for (i, m) in matches.enumerated() {
            let next = i + 1 < matches.count ? matches[i + 1].range.location : ns.length
            let text = ns.substring(with: NSRange(location: NSMaxRange(m.range), length: next - NSMaxRange(m.range)))
            plain += text
            if !text.trimmingCharacters(in: .whitespaces).isEmpty {
                words.append(LyricWord(start: timeValue(m, ns), end: 0, text: text))
            }
        }
        return (plain, words.isEmpty ? nil : words)
    }

    private static func cleanText(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{3000}", with: " ")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        t = leadingJunkRegex.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "")
        t = t.trimmingCharacters(in: .whitespaces)
        // 只有符号/数字没有文字的行（如 "-" "♪♪"）视为空行
        if !t.isEmpty, !t.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) {
            return ""
        }
        return t
    }

    /// 开头 15 秒内或结尾处的"乐器/角色：人名"短标签行（如 "电琴：喜子"）也是制作信息。
    private static func removingLabelCredits(_ entries: [Entry]) -> [Entry] {
        guard entries.count >= 3 else { return entries }
        let firstText = entries.firstIndex { !$0.text.isEmpty } ?? 0
        let lastText = entries.lastIndex { !$0.text.isEmpty } ?? entries.count - 1
        let headLimit = (entries[firstText].start) + 25
        return entries.enumerated().filter { (i, e) in
            if e.text.isEmpty { return true }
            let isHead = e.start <= headLimit
            let isTail = i >= lastText - 2 && i > firstText + 4
            guard isHead || isTail else { return true }
            let range = NSRange(e.text.startIndex..., in: e.text)
            // "项目/艺人统筹：xxx" 这类带冒号的，以及不带冒号的制作名单（"主题歌音乐专辑工作团队"）
            var hasLabel = labelColonRegex.firstMatch(in: e.text, range: range) != nil
                || creditWordsRegex.firstMatch(in: e.text, range: range) != nil
                || nameListRegex.firstMatch(in: e.text, range: range) != nil
            // 制作名单往往好几行挤在一两秒里（每行不到 1 秒），真正的歌词不会这么密
            if !hasLabel {
                let neighbours = entries.filter { !$0.text.isEmpty && $0.start != e.start && abs($0.start - e.start) <= 1.0 }
                hasLabel = neighbours.count >= 2
            }
            return !hasLabel
        }.map { $0.element }
    }

    /// 开头/结尾 25 秒内出现这些词的行，视为制作名单而不是歌词（只收歌词里几乎不会出现的词）
    private static let creditWordsRegex = try! NSRegularExpression(
        pattern: "团队|统筹|协力|鸣谢|特别感谢|短视频平台|工作室|企划|监制|编曲|混音|母带|词曲|作词|作曲|字幕组"
            + "|电视台|电台|博物院|传媒|微博|抖音|厂牌|赞助|主办|协办|承制|摄制|制片|出品|发行|版权|制作人|股份|有限公司")
    /// 一串用空格隔开的两三个字的人名（至少 4 个："张三 李四 王五 赵六"），是制作名单不是歌词
    private static let nameListRegex = try! NSRegularExpression(
        pattern: "^(?:[\\u4e00-\\u9fa5]{2,3}\\s+){3,}[\\u4e00-\\u9fa5]{2,3}\\s*$")
    private static let labelColonRegex = try! NSRegularExpression(
        pattern: "^\\s*([^\\s:：]{1,6})\\s*(?:[:：]|\\s+[-—]\\s+)\\s*(?:\\S.{0,40})$")

    static func isCreditLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        return creditRegex.firstMatch(in: trimmed, range: range) != nil
    }
}
