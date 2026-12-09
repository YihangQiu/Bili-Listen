import Foundation

/// 合集视频里的一首歌：歌词库里找到的歌词（时间从 0 开始，还没对到视频上）。
struct CollectionSong {
    var title: String
    var lyric: Lyric?
}

/// 某首歌在视频里的位置。
struct SongPlacement {
    var songIndex: Int
    /// 视频时间 = 歌词时间 + offset
    var offset: Double
    var start: Double
    var end: Double
    /// 对上的歌词行数 / 置信度（0~1）
    var matchedLines: Int
    var score: Double
}

/// 一个视频里有多首歌时，把"整段视频的唱歌识别结果"和"歌单里每首歌的歌词"对上号：
/// 对每首歌找出最合适的时间偏移（歌词里的句子 ↔ 识别出来的句子），再合成一条完整时间轴。
/// 对不上的歌、歌曲之间没歌词的部分，用识别出来的文字补上。
enum CollectionAligner {
    private static let binSeconds: Double = 3
    private static let tolerance: Double = 5
    private static let minVoteSimilarity = 0.45
    private static let minMatchSimilarity = 0.35

    struct Candidate {
        var offset: Double
        var weight: Double
        var matchedLines = 0
        var score = 0.0
    }

    // MARK: - 文字相似度

    static func normalized(_ s: String) -> String {
        s.unicodeScalars.filter { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) }
            .map(String.init).joined().lowercased()
    }

    static func bigrams(_ s: String) -> Set<String> {
        guard s.count >= 2 else { return [] }
        let chars = Array(s)
        var out: Set<String> = []
        for i in 0..<(chars.count - 1) { out.insert(String(chars[i...i + 1])) }
        return out
    }

    static func dice(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        return 2 * Double(a.intersection(b).count) / Double(a.count + b.count)
    }

    // MARK: - 单首歌：找出可能的偏移

    /// 返回按可能性排序的几个偏移候选（最好的在前）。
    /// - Parameter relaxed: 放宽相似度要求（用于"夹在两首歌之间、范围已知"的歌）
    static func candidates(song lyric: Lyric, transcript: [ASRSegment], relaxed: Bool = false) -> [Candidate] {
        let lines = lyric.lines.filter { normalized($0.text).count >= 3 }
        let minVote = relaxed ? 0.3 : minVoteSimilarity
        let minMatch = relaxed ? 0.28 : minMatchSimilarity
        guard lines.count >= 3 else { return [] }
        var segs: [(start: Double, text: String, grams: Set<String>)] = []
        for seg in transcript {
            let text = normalized(seg.text)
            guard text.count >= 3 else { continue }
            segs.append((start: seg.start, text: text, grams: bigrams(text)))
        }
        guard !segs.isEmpty else { return [] }

        // 1. 投票：歌词的某一句和识别出的某一句很像 → 它们的时间差就是候选偏移
        var votes: [(offset: Double, weight: Double)] = []
        for line in lines {
            let text = normalized(line.text)
            let grams = bigrams(text)
            guard grams.count >= 2 else { continue }
            let lengthWeight = min(1, Double(text.count) / 8)
            for seg in segs {
                let sim = dice(grams, seg.grams)
                if sim >= minVote { votes.append((seg.start - line.start, sim * lengthWeight)) }
            }
        }
        guard !votes.isEmpty else { return [] }

        // 2. 按时间差聚类，取权重最大的几簇。用"滑动窗口找最密集处 + 加权中位数"，
        //    个别离谱的时间点（比如一段识别结果的第一句，起点常偏早几秒）不会把结果带偏。
        var remaining = votes
        var out: [Candidate] = []
        while !remaining.isEmpty, out.count < 4 {
            var best: (center: Double, sum: Double, members: [(offset: Double, weight: Double)]) = (0, -1, [])
            for v in remaining {
                let members = remaining.filter { abs($0.offset - v.offset) <= 2.5 }
                let sum = members.reduce(0) { $0 + $1.weight }
                if sum > best.sum { best = (v.offset, sum, members) }
            }
            let sorted = best.members.sorted { $0.offset < $1.offset }
            let total = sorted.reduce(0) { $0 + $1.weight }
            var cumulative = 0.0
            var offset = sorted.first?.offset ?? best.center
            for m in sorted {
                cumulative += m.weight
                if cumulative >= total / 2 { offset = m.offset; break }
            }
            var c = Candidate(offset: offset, weight: best.sum)
            evaluate(&c, lines: lines, segs: segs, minMatch: minMatch)
            out.append(c)
            remaining.removeAll { abs($0.offset - best.center) <= 20 }
        }
        return out.sorted { $0.score > $1.score }
    }

    /// 在给定偏移附近逐行核对：多少行歌词能在识别结果里找到。
    private static func evaluate(_ c: inout Candidate, lines: [LyricLine],
                                 segs: [(start: Double, text: String, grams: Set<String>)], minMatch: Double) {
        var support = 0.0
        var matched = 0
        for line in lines {
            let target = line.start + c.offset
            let grams = bigrams(normalized(line.text))
            guard grams.count >= 2 else { continue }
            var best = 0.0
            for seg in segs where abs(seg.start - target) <= tolerance {
                best = max(best, dice(grams, seg.grams))
            }
            if best >= minMatch {
                matched += 1
                support += min(1, best / 0.7)
            }
        }
        c.matchedLines = matched
        // 一首歌通常有 20~40 行，能对上其中一小部分就足够确定位置
        c.score = support / Double(max(4, min(lines.count, 20)))
    }

    // MARK: - 整个视频

    struct Result {
        var placements: [SongPlacement]
        var lines: [LyricLine]
    }

    /// 对齐整个视频。
    /// - Parameter hints: 已经知道大概在哪、可以放宽要求硬对的歌曲（歌单下标 → 时间段）
    static func align(transcript rawTranscript: [ASRSegment], songs: [CollectionSong],
                      hints: [Int: (start: Double, end: Double)] = [:]) -> Result {
        let transcript = rawTranscript.filter { !$0.text.isEmpty && !TranscriptCleaner.isHallucination($0.text) }
        var options: [[Candidate]] = []
        for (i, song) in songs.enumerated() {
            guard let lyric = song.lyric else { options.append([]); continue }
            let strict = candidates(song: lyric, transcript: transcript).filter { $0.matchedLines >= 2 && $0.score >= 0.12 }
            if strict.isEmpty, let hint = hints[i] {
                // 范围已知：放宽相似度，但位置必须落在这一段时间里
                let loose = candidates(song: lyric, transcript: transcript, relaxed: true).filter { c in
                    guard c.matchedLines >= 2, let first = lyric.lines.first(where: { !$0.text.isEmpty }) else { return false }
                    let start = first.start + c.offset
                    return start >= hint.start - 8 && start <= hint.end - 15
                }
                options.append(loose)
            } else {
                options.append(strict)
            }
        }
        let placements = place(options: options, songs: songs)
        return compose(placements: placements, transcript: transcript, songs: songs)
    }

    /// 按把握从高到低，给每首歌挑一个不和已放好的歌冲突的位置。
    private static func place(options: [[Candidate]], songs: [CollectionSong]) -> [SongPlacement] {
        let order = options.indices.sorted { (options[$0].first?.score ?? 0) > (options[$1].first?.score ?? 0) }
        var placements: [SongPlacement] = []
        for i in order {
            for c in options[i] {
                guard let lyric = songs[i].lyric,
                      let first = lyric.lines.first(where: { !$0.text.isEmpty }),
                      let last = lyric.lines.last(where: { !$0.text.isEmpty }) else { break }
                let start = first.start + c.offset, end = last.end + c.offset
                let clash = placements.contains { min(end, $0.end) - max(start, $0.start) > 4 }
                if clash { continue }
                placements.append(SongPlacement(songIndex: i, offset: c.offset, start: start, end: end,
                                                matchedLines: c.matchedLines, score: c.score))
                break
            }
        }
        return placements.sorted { $0.start < $1.start }
    }

    /// 实在对不上文字的歌：如果它被夹在两首已对上的歌之间，且这段时间的长度和这首歌差不多，
    /// 就按位置推断（前后留白对半分）。置信度为 0 表示"推断"。
    static func inferredPlacements(_ result: Result, songs: [CollectionSong], duration: Double) -> [SongPlacement] {
        var extra: [SongPlacement] = []
        for (i, song) in songs.enumerated() where !result.placements.contains(where: { $0.songIndex == i }) {
            guard let lyric = song.lyric,
                  let first = lyric.lines.first(where: { !$0.text.isEmpty }),
                  let last = lyric.lines.last(where: { !$0.text.isEmpty }) else { continue }
            // 只认"前一首、后一首都已经对上"的歌
            guard let before = result.placements.first(where: { $0.songIndex == i - 1 }),
                  let after = result.placements.first(where: { $0.songIndex == i + 1 }) else { continue }
            let window = after.start - before.end
            let span = last.start - first.start
            // 歌的长度（含前奏、尾奏）应与时间段相当
            guard span > 20, window >= span * 0.9, window <= span * 2.2 else { continue }
            let offset = before.end + (window - span) / 2 - first.start
            extra.append(SongPlacement(songIndex: i, offset: offset, start: first.start + offset, end: last.end + offset,
                                       matchedLines: 0, score: 0))
        }
        return extra
    }

    /// 把定位结果合成一条时间轴：放好的歌用真实歌词，其余时间段用识别出的文字。
    static func compose(placements: [SongPlacement], transcript rawTranscript: [ASRSegment], songs: [CollectionSong]) -> Result {
        let transcript = rawTranscript.filter { !$0.text.isEmpty && !TranscriptCleaner.isHallucination($0.text) }
        let placements = placements.sorted { $0.start < $1.start }
        var lines: [LyricLine] = []
        // 每首歌第一句歌词的时间，用来在前面插一行歌名
        var songStarts: [(title: String, start: Double)] = []
        for p in placements {
            guard let lyric = songs[p.songIndex].lyric else { continue }
            var shifted = lyric.lines.map { line -> LyricLine in
                var l = line
                l.start = line.start + p.offset
                l.end = line.end + p.offset
                l.words = line.words?.map { LyricWord(start: $0.start + p.offset, end: $0.end + p.offset, text: $0.text) }
                return l
            }
            if let firstText = shifted.firstIndex(where: { !$0.text.isEmpty }), firstText > 0 {
                shifted.removeFirst(firstText)
            }
            if let lastText = shifted.lastIndex(where: { !$0.text.isEmpty }) {
                shifted.removeSubrange((lastText + 1)...)
            }
            if let first = shifted.first, !songs[p.songIndex].title.isEmpty {
                songStarts.append(("♪ " + songs[p.songIndex].title, first.start))
            }
            lines.append(contentsOf: shifted)
        }
        for seg in transcript {
            // 落在某首歌时间范围内（按中点算）的识别文字不再显示，用真实歌词
            let mid = (seg.start + seg.end) / 2
            let insideSong = placements.contains { mid >= $0.start - 1 && mid <= $0.end + 1 }
            if !insideSong, !seg.text.isEmpty {
                lines.append(LyricLine(start: seg.start, end: seg.end, text: seg.text, translation: nil, words: nil))
            }
        }
        lines.sort { $0.start < $1.start }
        // 歌曲开始前如果有空档（前奏、串场），显示歌名
        for (title, start) in songStarts.reversed() {
            guard let index = lines.firstIndex(where: { abs($0.start - start) < 0.001 }) else { continue }
            let previousEnd = index > 0 ? lines[index - 1].end : 0
            let gap = start - previousEnd
            if gap >= 4 {
                let lead = min(6, gap - 1)
                lines.insert(LyricLine(start: start - lead, end: start, text: title, translation: nil, words: nil), at: index)
            }
        }
        // 时间必须递增
        var result: [LyricLine] = []
        for var line in lines {
            if let last = result.last {
                if line.start < last.start + 0.05 {
                    if normalized(line.text) == normalized(last.text) { continue }
                    line.start = last.start + 0.05
                }
                if line.end < line.start { line.end = line.start + 0.4 }
            }
            result.append(line)
        }
        return Result(placements: placements, lines: result)
    }
}
