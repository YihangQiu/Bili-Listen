import Foundation
import AppKit

/// 命令行自测：`BiliLyrics --selftest`，验证解析、接口与歌词匹配链路，输出 JSON 报告并返回退出码。
extension SelfTest {
    /// 调试：打印某个视频分P的候选歌词打分。用法：--resolve BV xxx p
    static func debugResolve(bvid: String, page: Int) async {
        let info = try? await BiliAPI.videoInfo(bvid: bvid)
        guard let info else { print("videoInfo failed"); return }
        let item = info.page(page)
        let q = TitleParser.make(videoTitle: info.title, owner: info.owner, partName: item?.part,
                                 isMultiPart: info.pages.count > 1, duration: Double(item?.duration ?? 0))
        print("query:", q.titles, q.artists, q.queries, "dur", q.videoDuration)
        for kw in q.queries.prefix(2) {
            let sq = SearchQuery(keyword: kw, title: q.titles.first, artist: q.artists.first)
            for p in LyricsResolver.providers {
                do {
                    let list = try await p.search(sq, limit: 8)
                    print("   provider \(p.name): \(list.count) results")
                } catch {
                    print("   provider \(p.name): ERROR \(error)")
                }
            }
            let cands = await LyricsResolver.searchAll(sq, limit: 8)
            let ranked = cands.map { ($0, LyricsResolver.score($0, q)) }.sorted { $0.1.total > $1.1.total }
            print("-- keyword:", kw, "candidates:", cands.count)
            for (c, s) in ranked.prefix(8) {
                print(String(format: "   %.2f ok=%d  %@ | %@ | dur=%.0f  %@", s.total, s.ok ? 1 : 0, c.provider, c.id, c.duration, "\(c.title) - \(c.artist) [\(s.detail)]"))
            }
            for (c, s) in ranked.prefix(3) where s.ok {
                let l = try? await LyricsResolver.fetch(candidate: c)
                print("   fetch \(c.provider) -> lines=\(l?.lines.count ?? -1) instrumental=\(l?.instrumental ?? false) first=\(l?.lines.first?.text ?? "")")
                if let l, !l.lines.isEmpty { break }
            }
        }
    }
}

/// 读取当前页面的概要（地址、标题、UA、正文开头），用于确认页面没有被拦截或报错。
enum PageSummary {
    static let script = """
    (function () {
      try {
        return JSON.stringify({
          href: location.href,
          title: document.title,
          ua: navigator.userAgent,
          body: ((document.body && document.body.innerText) || '').replace(/\\s+/g, ' ').slice(0, 500),
          videos: document.querySelectorAll('video').length
        });
      } catch (e) { return JSON.stringify({ err: String(e) }); }
    })()
    """
}

/// 截取视频当前画面（用于 OCR 校验歌词同步）。
enum FrameCapture {
    static let script = """
    (function () {
      try {
        var v = document.querySelector('video');
        if (!v || !v.videoWidth) return JSON.stringify({ err: 'novideo' });
        var c = document.createElement('canvas');
        var scale = Math.min(1, 1280 / v.videoWidth);
        c.width = Math.round(v.videoWidth * scale); c.height = Math.round(v.videoHeight * scale);
        c.getContext('2d').drawImage(v, 0, 0, c.width, c.height);
        return JSON.stringify({ t: v.currentTime, w: c.width, h: c.height, data: c.toDataURL('image/jpeg', 0.8) });
      } catch (e) { return JSON.stringify({ err: String(e) }); }
    })()
    """
}

enum PageDiagnostics {
    /// 在 B 站页面里执行，返回播放器相关的 DOM 信息（JSON 字符串）。
    static let script = """
    (function () {
      function info(v) { try { return { tag: v.tagName, readyState: v.readyState, duration: v.duration, currentTime: v.currentTime, paused: v.paused, src: (v.currentSrc || v.src || '').slice(0, 80), inShadow: !!v.getRootNode().host }; } catch (e) { return { err: String(e) }; } }
      var videos = [];
      function scan(root, depth) {
        if (depth > 6) return;
        var els = root.querySelectorAll('video');
        for (var i = 0; i < els.length; i++) videos.push(info(els[i]));
        var all = root.querySelectorAll('*');
        for (var j = 0; j < all.length; j++) { var el = all[j]; if (el.shadowRoot) scan(el.shadowRoot, depth + 1); }
      }
      scan(document, 0);
      var bwp = document.querySelectorAll('bwp-video');
      var player = document.querySelector('.bpx-player-container, #bilibili-player, .bilibili-player-area, .bpx-player-video-area, #player');
      var bridge = window.__biliLyricsBridge;
      var snap = null; try { snap = bridge ? bridge.snapshot() : null; } catch (e) { snap = String(e); }
      var ms = typeof MediaSource !== 'undefined' || typeof ManagedMediaSource !== 'undefined';
      return JSON.stringify({ ua: navigator.userAgent, href: location.href, title: document.title, ready: document.readyState,
        visibility: document.visibilityState, hasFocus: document.hasFocus(),
        videos: videos, bwpCount: bwp.length, player: player ? (player.className || player.id).toString().slice(0, 60) : null,
        bridge: typeof bridge, snapshot: snap, hasMSE: ms, playBtn: !!document.querySelector('.bpx-player-video-btn, .bilibili-player-video-btn, .bpx-player-ctrl-play'),
        bodyClasses: document.body.className.slice(0, 120) });
    })()
    """
}

enum SelfTest {
    struct Case {
        var name: String
        var passed: Bool
        var detail: String
    }

    /// offline：只跑不联网的部分（隐含 quick）
    static func run(quick: Bool, offline: Bool = false) async -> Int {
        let quick = quick || offline
        var cases: [Case] = []
        func check(_ name: String, _ cond: Bool, _ detail: String = "") {
            cases.append(Case(name: name, passed: cond, detail: detail))
            print((cond ? "PASS " : "FAIL ") + name + (detail.isEmpty ? "" : "  — " + detail))
        }

        // ---------- 1. LRC 解析 ----------
        let sample = """
        [ti:测试]
        [ar:某人]
        [00:00.00]作词 : 测试
        [00:01.00]作曲：测试
        [00:10.50]第一行歌词
        [00:15.20]第二行歌词
        [00:20.00][00:25.00]
        [00:30.00]<00:30.00>逐字 <00:31.00>歌词 <00:32.00>测试
        """
        let trans = "[00:10.50]Line 1\n[00:15.20]Line 2\n[00:30.00]Word by word"
        let lyric = LRCParser.parse(sample, translation: trans, source: "test")
        check("LRC: 制作信息被过滤", lyric.lines.allSatisfy { !$0.text.contains("作词") && !$0.text.contains("作曲") },
              lyric.lines.map { $0.text }.joined(separator: " | "))
        check("LRC: 行数正确（含空白间奏行）", lyric.lines.count == 5, "count=\(lyric.lines.count)")
        check("LRC: 索引定位", lyric.index(at: 12) == 0 && lyric.index(at: 16) == 1 && lyric.index(at: 22) == 2
              && lyric.index(at: 33) == 4 && lyric.index(at: 5) == nil,
              "idx(12)=\(lyric.index(at: 12).map(String.init) ?? "nil") idx(33)=\(lyric.index(at: 33).map(String.init) ?? "nil")")
        check("LRC: 翻译对齐", lyric.lines[0].translation == "Line 1" && lyric.lines[1].translation == "Line 2"
              && lyric.lines[4].translation == "Word by word",
              "\(lyric.lines[0].translation ?? "nil") / \(lyric.lines[4].translation ?? "nil")")
        check("LRC: 逐字时间标签", lyric.lines[4].words?.count == 3 && lyric.lines[4].text == "逐字 歌词 测试",
              "words=\(lyric.lines[4].words?.count ?? -1) text=\(lyric.lines[4].text)")
        check("LRC: 下一行查找", lyric.nextTextIndex(after: 1) == 4 && lyric.nextTextIndex(after: 4) == nil)

        let offsetSample = "[offset:500]\n[00:10.00]你好\n[00:20.00]世界"
        let offLyric = LRCParser.parse(offsetSample, source: "t")
        check("LRC: offset 标签生效", abs(offLyric.lines[0].start - 9.5) < 0.001, "start=\(offLyric.lines[0].start)")

        // ---------- 2. 标题解析 ----------
        let multi = TitleParser.make(videoTitle: "【赵雷50首歌曲合集】带滚动歌词（分P）", owner: "典藏音乐",
                                     partName: "我记得", isMultiPart: true, duration: 328)
        check("标题: 多P合集识别歌手+分P歌名", multi.titles.first == "我记得" && multi.artists.first == "赵雷"
              && multi.queries.first == "赵雷 我记得" && multi.displayName == "我记得 - 赵雷",
              "titles=\(multi.titles) artists=\(multi.artists) queries=\(multi.queries) display=\(multi.displayName)")
        let t1 = TitleParser.make(videoTitle: "周杰伦《晴天》官方MV", owner: "某人", partName: nil, isMultiPart: false, duration: 269)
        check("标题: 书名号歌名+前置歌手", t1.titles.first == "晴天" && t1.artists.first == "周杰伦",
              "titles=\(t1.titles) artists=\(t1.artists)")
        let t2 = TitleParser.make(videoTitle: "邓紫棋 - 光年之外【4K】_哔哩哔哩_bilibili", owner: "x", partName: nil, isMultiPart: false, duration: 235)
        check("标题: 歌手 - 歌名", t2.titles.first == "光年之外" && t2.artists.first == "邓紫棋" && t2.queries.first == "邓紫棋 光年之外",
              "titles=\(t2.titles) artists=\(t2.artists) queries=\(t2.queries)")
        let t3 = TitleParser.make(videoTitle: "【4K】【1080P】林俊杰-江南 (官方MV)", owner: "x", partName: nil, isMultiPart: false, duration: 262)
        check("标题: 噪音标签过滤+无空格连字符", t3.titles.first == "江南" && t3.artists.first == "林俊杰",
              "titles=\(t3.titles) artists=\(t3.artists)")
        let t4 = TitleParser.make(videoTitle: "【邓紫棋】光年之外 (Live)", owner: "x", partName: nil, isMultiPart: false, duration: 300)
        check("标题: 【歌手】歌名", t4.titles.first == "光年之外 (Live)" && t4.artists.first == "邓紫棋",
              "titles=\(t4.titles) artists=\(t4.artists)")
        let t5 = TitleParser.make(videoTitle: "【纯音乐】放松钢琴曲 2小时", owner: "x", partName: nil, isMultiPart: false, duration: 7200)
        check("标题: 纯音乐跳过", t5.skipReason != nil, t5.skipReason ?? "nil")
        let t6 = TitleParser.make(videoTitle: "赵雷歌曲合集", owner: "x", partName: "01 成都", isMultiPart: true, duration: 326)
        check("标题: 分P序号前缀去除", t6.titles.first == "成都" && t6.artists.first == "赵雷",
              "titles=\(t6.titles) artists=\(t6.artists)")
        let t7 = TitleParser.make(videoTitle: "小提琴曲合集 3小时", owner: "x", partName: nil, isMultiPart: false, duration: 10800)
        check("标题: 长视频合集跳过", t7.skipReason != nil, t7.skipReason ?? "nil")
        let t8 = TitleParser.make(videoTitle: "Taylor Swift - Love Story (Official Music Video)", owner: "x",
                                  partName: nil, isMultiPart: false, duration: 237)
        check("标题: 英文歌手 - 歌名", t8.titles.first == "Love Story (Official Music Video)" && t8.artists.first == "Taylor Swift",
              "titles=\(t8.titles) artists=\(t8.artists)")

        // ---------- 3. 打分 ----------
        let good = LyricCandidate(provider: "网易云", id: "1", title: "我记得", artist: "赵雷", album: "", duration: 329.9)
        let bad = LyricCandidate(provider: "网易云", id: "2", title: "我记得", artist: "张学友", album: "", duration: 240)
        let sg = LyricsResolver.score(good, multi)
        let sb = LyricsResolver.score(bad, multi)
        check("打分: 时长接近+歌手匹配的候选胜出", sg.ok && sg.total > sb.total,
              "good=\(sg.detail) bad=\(sb.detail)")

        // ---------- 3.5 合集歌单 / 对齐 / 清洗 / 颜色 ----------
        let c1 = TitleParser.make(videoTitle: "【王力宏】精选歌单合集《我们的歌》《心跳》《大城小爱》", owner: "某人",
                                  partName: nil, isMultiPart: false, duration: 2390)
        check("合集: 书名号歌单解析", c1.isCollection && c1.songList == ["我们的歌", "心跳", "大城小爱"]
              && c1.artists.first == "王力宏" && c1.isSinging && c1.skipReason == nil,
              "songs=\(c1.songList) artists=\(c1.artists) skip=\(c1.skipReason ?? "nil")")
        let c2 = TitleParser.make(videoTitle: "周杰伦经典歌单：晴天、七里香、稻香、夜曲", owner: "某人",
                                  partName: nil, isMultiPart: false, duration: 1500)
        check("合集: 顿号歌单解析", c2.songList == ["晴天", "七里香", "稻香", "夜曲"] && c2.artists.first == "周杰伦",
              "songs=\(c2.songList) artists=\(c2.artists)")
        let c3 = TitleParser.make(videoTitle: "周杰伦《晴天》官方MV", owner: "某人", partName: nil, isMultiPart: false, duration: 269)
        check("合集: 单首歌不算合集", !c3.isCollection && c3.skipReason == nil, "songs=\(c3.songList)")
        let c4 = TitleParser.make(videoTitle: "【赵雷】成都、理想 深夜电台", owner: "某人", partName: nil, isMultiPart: false, duration: 520)
        check("合集: 普通标题不误判", !c4.isCollection, "songs=\(c4.songList)")
        let c5 = TitleParser.make(videoTitle: "【赵雷】成都 演唱会现场", owner: "某人", partName: nil, isMultiPart: false, duration: 520)
        check("合集: 带歌手提示的普通标题不误判", !c5.isCollection && c5.artists.first == "赵雷",
              "songs=\(c5.songList) titles=\(c5.titles)")

        let t9 = TitleParser.make(videoTitle: "一期视频看懂物理AI：大模型这么强，为啥一到现实就翻车？", owner: "老石谈芯",
                                  partName: nil, isMultiPart: false, duration: 1686)
        check("分类: 讲解视频按说话生成字幕", t9.isTalk && t9.skipReason != nil && !t9.isSinging,
              "talk=\(t9.isTalk) skip=\(t9.skipReason ?? "nil")")
        check("分类: 歌曲不会被当成讲解", !TitleParser.looksLikeTalk("周杰伦《晴天》官方MV")
              && !TitleParser.looksLikeTalk("邓紫棋 - 光年之外") && !TitleParser.looksLikeTalk("翻唱教学：如何唱好高音")
              && TitleParser.looksLikeTalk("5分钟看懂大模型原理") && TitleParser.looksLikeMusic("王力宏 演唱会现场 4K"),
              "")
        check("分类: 音乐分区编号", BiliVideoInfo.musicCategories.contains(130) && !BiliVideoInfo.musicCategories.contains(231), "")
        let marker = LRCParser.parseSubtitleBody([JSON(["from": 1, "to": 3, "content": "♪ 音乐 ♪"]),
                                                  JSON(["from": 3, "to": 5, "content": "直接控制这些机器人"])],
                                                 source: "s", title: "", artist: "")
        check("字幕: 声音标记不算有效内容", marker.lines.count == 2 && marker.meaningfulLineCount == 1, "\(marker.meaningfulLineCount)")

        let lrcA = LRCParser.parse("[00:05.00]第一句歌词内容\n[00:10.00]第二句歌词内容\n[00:15.00]第三句歌词内容\n[00:20.00]第四句歌词内容\n[00:25.00]第五句歌词内容",
                                   source: "test", title: "甲歌", artist: "甲")
        let lrcB = LRCParser.parse("[00:03.00]乙的第一句\n[00:08.00]乙的第二句\n[00:13.00]乙的第三句\n[00:18.00]乙的第四句",
                                   source: "test", title: "乙歌", artist: "乙")
        let noisy: [ASRSegment] = [
            ASRSegment(start: 3, end: 5, text: "作曲：小泉"),
            ASRSegment(start: 125, end: 130, text: "第一句歌词内容"),
            ASRSegment(start: 130, end: 135, text: "第二句歌词内蓉"),
            ASRSegment(start: 140, end: 145, text: "第四句歌词内容"),
            ASRSegment(start: 333, end: 336, text: "乙的第一句"),
            ASRSegment(start: 338, end: 341, text: "乙的第二句"),
            ASRSegment(start: 343, end: 346, text: "乙的第叁句"),
        ]
        let aligned = CollectionAligner.align(transcript: noisy, songs: [CollectionSong(title: "甲歌", lyric: lrcA),
                                                                        CollectionSong(title: "乙歌", lyric: lrcB)])
        check("合集: 两首歌各自定位到正确时间",
              aligned.placements.count == 2 && abs(aligned.placements[0].offset - 120) < 0.5 && abs(aligned.placements[1].offset - 330) < 0.5,
              aligned.placements.map { String(format: "第%d首 偏移%.1f 对上%d行 置信%.2f", $0.songIndex + 1, $0.offset, $0.matchedLines, $0.score) }
                .joined(separator: "; "))
        check("合集: 合成时间轴递增、带歌名、无幻觉",
              zip(aligned.lines, aligned.lines.dropFirst()).allSatisfy { $0.start < $1.start }
              && aligned.lines.contains { $0.text == "♪ 甲歌" } && aligned.lines.contains { $0.text == "♪ 乙歌" }
              && !aligned.lines.contains { $0.text.contains("作曲") }
              && aligned.lines.contains { abs($0.start - 135) < 0.01 && $0.text == "第三句歌词内容" }
              && !aligned.lines.contains { $0.start > 0 && $0.start < 119 && $0.text.contains("作曲") },
              aligned.lines.prefix(6).map { String(format: "%.1f %@", $0.start, $0.text) }.joined(separator: " / "))

        let cleaned = TranscriptCleaner.clean([
            ASRSegment(start: 0, end: 1, text: "作词：小泉 作曲：小泉"),
            ASRSegment(start: 1, end: 2, text: "Zither Harp"),
            ASRSegment(start: 10, end: 12, text: "物理AI,麻烦才会"),
            ASRSegment(start: 12, end: 13, text: "重复的句子"),
            ASRSegment(start: 13, end: 14, text: "重复的句子"),
            ASRSegment(start: 14, end: 15, text: "重复的句子"),
            ASRSegment(start: 15, end: 16, text: "重复的句子"),
            ASRSegment(start: 20, end: 23, text: "Chess GPT 或者 Deep Seek 直接控制,这些机器人"),
        ])
        check("清洗: 去掉幻觉和循环，半角标点转全角",
              !cleaned.contains { $0.text.contains("作曲") || $0.text.contains("Zither") || $0.text.contains("重复的句子") }
              && cleaned.contains { $0.text == "物理AI，麻烦才会" }
              && cleaned.contains { $0.text == "Chess GPT 或者 Deep Seek 直接控制，这些机器人" },
              cleaned.map { $0.text }.joined(separator: " | "))

        check("颜色: 十六进制解析与往返",
              NSColor(hex: "#12ABEF")?.hexString == "#12ABEF" && NSColor(hex: "FFFFFF") != nil && NSColor(hex: "#12345") == nil,
              "roundtrip=\(NSColor(hex: "#12ABEF")?.hexString ?? "nil")")
        check("颜色: 预设配色都有效", LyricColors.presets.allSatisfy { p in
            [p.colors.text, p.colors.highlight, p.colors.stroke].allSatisfy { NSColor(hex: $0) != nil }
        }, "\(LyricColors.presets.count) 套预设")

        // 联网部分（B 站接口、三个歌词源）：--offline 时跳过，比如在不方便访问这些网站的构建机上
        if !offline {
            // ---------- 4. B 站接口 ----------
            do {
                let info = try await BiliAPI.videoInfo(bvid: "BV1mwHae7ELQ")
                check("B站API: 获取视频信息", info.pages.count >= 10 && info.title.contains("赵雷") && info.pages[0].part == "我记得",
                      "title=\(info.title) pages=\(info.pages.count) first=\(info.pages.first?.part ?? "") owner=\(info.owner)")
                let subs = try await BiliAPI.subtitles(bvid: "BV1mwHae7ELQ", cid: info.pages[0].cid)
                print("INFO B站字幕列表数量: \(subs.count)")
                let audio = try await BiliAPI.audioStreamCandidates(bvid: "BV1Whj66wEiq", cid: 39244073299)
                check("B站API: 取到音频流地址", !audio.isEmpty && audio.allSatisfy { $0.scheme == "https" }, "count=\(audio.count)")
            } catch {
                check("B站API: 获取视频信息", false, "\(error)")
            }

            // ---------- 5. 三个歌词源 ----------
            let sq = SearchQuery(keyword: "赵雷 我记得", title: "我记得", artist: "赵雷")
            for p in LyricsResolver.providers {
                do {
                    let list = try await p.search(sq, limit: 8)
                    let best = list.map { ($0, LyricsResolver.score($0, multi)) }.max { $0.1.total < $1.1.total }
                    check("歌词源 \(p.name): 搜索", !list.isEmpty && (best?.1.ok ?? false),
                          "count=\(list.count) best=\(best?.0.title ?? "")-\(best?.0.artist ?? "") dur=\(best?.0.duration ?? 0) \(best?.1.detail ?? "")")
                    if let b = best?.0 {
                        let l = try await LyricsResolver.fetch(candidate: b)
                        check("歌词源 \(p.name): 下载解析", l.lines.count >= 20 && l.lines.allSatisfy { !$0.text.contains("作词") },
                              "lines=\(l.lines.count) first=\(l.lines.first.map { "\(String(format: "%.1f", $0.start)) \($0.text)" } ?? "")")
                    }
                } catch {
                    check("歌词源 \(p.name): 搜索", false, "\(error)")
                }
            }
        }

        // ---------- 5.5 合集歌单查歌词 ----------
        if !quick {
            let songs = await LyricsResolver.fetchCollectionLyrics(titles: ["我们的歌", "心跳", "你不知道的事"], artist: "王力宏")
            check("合集: 歌单里的歌都找到歌词", songs.allSatisfy { ($0.lyric?.lines.count ?? 0) >= 10 },
                  songs.map { "\($0.title):\($0.lyric?.lines.count ?? 0)行" }.joined(separator: " "))
        }

        // ---------- 6. 完整匹配链路 ----------
        if !quick {
            let pages = [1, 2, 10]
            for p in pages {
                var state = PlaybackState()
                state.url = "https://www.bilibili.com/video/BV1mwHae7ELQ/?p=\(p)"
                state.bvid = "BV1mwHae7ELQ"
                state.page = p
                state.noVideo = false
                let outcome = await LyricsResolver.resolve(state: state)
                let n = outcome.lyric?.lines.count ?? 0
                check("链路: 分P\(p) 自动匹配歌词", n >= 20,
                      "display=\(outcome.query.displayName) source=\(outcome.lyric?.source ?? "") lines=\(n) note=\(outcome.note ?? "")")
                if let l = outcome.lyric {
                    let preview = l.lines.prefix(4).map { String(format: "%.1f", $0.start) + " " + $0.text }.joined(separator: " / ")
                    print("INFO   歌词预览: \(preview)")
                    let sorted = zip(l.lines, l.lines.dropFirst()).allSatisfy { $0.start <= $1.start }
                    check("链路: 分P\(p) 时间轴单调递增", sorted)
                }
            }
        }

        // ---------- 汇总 ----------
        let failed = cases.filter { !$0.passed }
        let report: [String: Any] = [
            "total": cases.count,
            "passed": cases.count - failed.count,
            "failed": failed.count,
            "cases": cases.map { ["name": $0.name, "passed": $0.passed, "detail": $0.detail] },
        ]
        if let json = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("bililyrics-selftest.json")
            try? json.write(to: url)
            print("报告已写入: \(url.path)")
        }
        print("结果: \(cases.count - failed.count)/\(cases.count) 通过")
        return failed.isEmpty ? 0 : 1
    }
}
