import AppKit

/// 命令行模式：`--selftest` 自测和各种 `--xxx` 调试命令，都不启动界面。用法见 docs/DEVELOPMENT.md。
/// 注意：main.swift 顶层出现 await 后，入口就是异步的；这里的命令必须直接 await，
/// 不能用"Task + semaphore.wait()"——那会堵住主线程，而任务恰好要排在主线程上，永远死锁。
enum ToolCommands {
    /// 调试命令写出中间文件的目录（系统的临时目录下，不进仓库）。
    static let outputDirectory: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bili-listen-debug", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private static let flags = ["--asr-bvid", "--asr", "--collection", "--dl", "--resolve2", "--merge", "--subs",
                               "--audio-urls", "--resolve", "--selftest"]

    /// 是不是命令行模式。main.swift 先用这个同步判断，是才去 await run（原因见 main.swift）。
    static func isRequested(_ arguments: [String]) -> Bool {
        flags.contains { arguments.contains($0) }
    }

    /// 处理命令行命令并返回退出码；不是命令行命令时返回 nil。
    static func run(_ arguments: [String]) async -> Int32? {
        // 对某个视频做完整转写。用法：--asr-bvid BV cid 秒数 是否唱歌
        if let a = tail("--asr-bvid", atLeast: 3, arguments) { return await transcribeVideo(a) }
        // 本地语音识别原型。用法：--asr <音频文件> <模型路径> [最多秒数] [是否唱歌 0/1] [起始秒]
        if let a = tail("--asr", atLeast: 2, arguments) { return await transcribeFile(a) }
        // 合集视频的歌单对齐。用法：--collection BV [--no-cache]
        if let a = tail("--collection", atLeast: 1, arguments) { return await alignCollection(a, arguments) }
        // 测试带进度的下载。用法：--dl 网址 目标文件
        if let a = tail("--dl", atLeast: 2, arguments) { return await download(a) }
        // 对某个视频跑完整的匹配流程（和软件里一样）。用法：--resolve2 BV [分P]
        if let a = tail("--resolve2", atLeast: 1, arguments) { return await resolveFull(a) }
        // 用已缓存的本机识别结果 + 一份 B 站字幕测试核对合并。用法：--merge BV cid cc.json [秒数]
        if let a = tail("--merge", atLeast: 3, arguments) { return await mergeSubtitles(a) }
        // 列出某视频的字幕轨道及有效行数。用法：--subs BV cid [秒数] [--sing]
        if let a = tail("--subs", atLeast: 2, arguments) { return await listSubtitles(a, arguments) }
        // 把音频流候选地址写到输出目录的 urls.txt。用法：--audio-urls BV cid
        if let a = tail("--audio-urls", atLeast: 2, arguments) { return await listAudioURLs(a) }
        // 打印候选歌词打分。用法：--resolve BV 分P
        if let a = tail("--resolve", atLeast: 2, arguments) {
            await SelfTest.debugResolve(bvid: a[0], page: int(a, 1))
            return 0
        }
        // 命令行自测模式（--quick 跳过联网的完整匹配；--offline 只跑不联网的部分）
        if arguments.contains("--selftest") {
            return Int32(await SelfTest.run(quick: arguments.contains("--quick"), offline: arguments.contains("--offline")))
        }
        return nil
    }

    /// 取出 `--命令` 后面的全部参数；命令不存在或参数少于 atLeast 个时返回 nil。
    private static func tail(_ flag: String, atLeast: Int, _ arguments: [String]) -> [String]? {
        guard let i = arguments.firstIndex(of: flag), arguments.count >= i + 1 + atLeast else { return nil }
        return Array(arguments[(i + 1)...])
    }

    /// 参数里的数字/开关（可以省略；省略时为 0 / false）
    private static func int(_ a: [String], _ i: Int) -> Int { i < a.count ? (Int(a[i]) ?? 0) : 0 }
    private static func double(_ a: [String], _ i: Int) -> Double { i < a.count ? (Double(a[i]) ?? 0) : 0 }
    private static func flag(_ a: [String], _ i: Int) -> Bool { i < a.count && a[i] == "1" }

    /// 把调试用的中间结果写成 JSON，并告诉用户写到了哪里。
    private static func writeJSON<T: Encodable>(_ value: T, _ name: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        let url = outputDirectory.appendingPathComponent(name)
        if (try? data.write(to: url)) != nil { print("已写入 \(url.path)") }
    }

    // MARK: - 语音识别

    /// cid 为 0 用第一个分P；秒数 > 0 表示只识别前一段，且不读写缓存
    private static func transcribeVideo(_ a: [String]) async -> Int32 {
        let bv = a[0]
        let info = try? await BiliAPI.videoInfo(bvid: bv)
        let cid = int(a, 1) > 0 ? int(a, 1) : (info?.pages.first?.cid ?? 0)
        let limit = double(a, 2)
        let duration = limit > 0 ? limit : (info?.pages.first.map { Double($0.duration) } ?? 0)
        let t0 = Date()
        do {
            var job = TranscriptService.Job(bvid: bv, cid: cid, duration: duration, priorityTime: 0, singing: flag(a, 3))
            job.allowCache = (limit <= 0)
            let segments = try await TranscriptService.shared.transcribe(
                job: job,
                onProgress: { done, total, status in print(String(format: "进度 %.0f/%.0f  %@", done, total, status)) },
                onUpdate: { _ in })
            print("转写完成：\(segments.count) 段，总用时 \(String(format: "%.1f", Date().timeIntervalSince(t0))) 秒")
            for seg in segments.prefix(80) {
                print(String(format: "[%7.2f - %7.2f] %@", seg.start, seg.end, seg.text))
            }
            return 0
        } catch {
            print("失败：\(error.localizedDescription)")
            return 1
        }
    }

    private static func transcribeFile(_ a: [String]) async -> Int32 {
        let t0 = Date()
        do {
            let samples = try AudioDecoder.decodeMono16k(url: URL(fileURLWithPath: a[0]))
            print("解码完成：\(samples.count / 16000) 秒音频，用时 \(String(format: "%.1f", Date().timeIntervalSince(t0))) 秒")
            let t1 = Date()
            var count = 0
            try WhisperEngine.shared.transcribe(samples: samples, modelPath: a[1], singing: flag(a, 3),
                                                offsetSeconds: double(a, 4), maxSeconds: double(a, 2)) { seg in
                count += 1
                print(String(format: "[%7.2f - %7.2f] %@", seg.start, seg.end, seg.text))
            }
            print("识别完成：\(count) 段，用时 \(String(format: "%.1f", Date().timeIntervalSince(t1))) 秒")
            return 0
        } catch {
            print("失败：\(error.localizedDescription)")
            return 1
        }
    }

    // MARK: - 合集 / 字幕

    private static func alignCollection(_ a: [String], _ arguments: [String]) async -> Int32 {
        let bv = a[0]
        let t0 = Date()
        guard let info = try? await BiliAPI.videoInfo(bvid: bv), let page = info.pages.first else {
            print("取不到视频信息")
            return 1
        }
        let query = TitleParser.make(videoTitle: info.title, owner: info.owner, partName: page.part,
                                     isMultiPart: info.pages.count > 1, duration: Double(page.duration))
        print("标题：\(info.title)")
        print("歌单（\(query.songList.count) 首）：\(query.songList.joined(separator: "、"))  歌手：\(query.artists.joined(separator: "/"))")
        let songs = await LyricsResolver.fetchCollectionLyrics(titles: query.songList, artist: query.artists.first)
        for (i, song) in songs.enumerated() {
            if let l = song.lyric { writeJSON(l.lines, "lrc_\(i).json") }
        }
        for song in songs {
            print("  《\(song.title)》 → \(song.lyric.map { "\($0.source) \($0.artist) 行数\($0.lines.count)" } ?? "没找到歌词")")
        }
        do {
            var job = TranscriptService.Job(bvid: bv, cid: page.cid, duration: Double(page.duration), priorityTime: 0, singing: true)
            if arguments.contains("--no-cache") { job.allowCache = false }
            var segments = try await TranscriptService.shared.transcribe(job: job, onProgress: { _, _, _ in }, onUpdate: { _ in })
            print("转写 \(segments.count) 段，用时 \(Int(Date().timeIntervalSince(t0))) 秒")
            // 实验环境变量 BL_CC：改用一份 B 站字幕文件当识别结果（测"先用 B 站字幕对歌"）
            if let path = ProcessInfo.processInfo.environment["BL_CC"],
               let lines = try? JSONDecoder().decode([LyricLine].self, from: Data(contentsOf: URL(fileURLWithPath: path))) {
                segments = TranscriptCleaner.clean(lines.map { ASRSegment(start: $0.start, end: $0.end, text: $0.text) })
                print("改用 B 站字幕 \(segments.count) 段（\(path)）")
            }
            var result = CollectionAligner.align(transcript: segments, songs: songs)
            for phase in LyricsResolver.retryPhases {
                let windows = LyricsResolver.unresolvedWindows(result, songs: songs, duration: Double(page.duration))
                guard !windows.isEmpty else { break }
                for window in windows {
                    print("  重新识别《\(window.title)》 \(Int(window.start))-\(Int(window.end)) 秒（相位 \(Int(phase))）…")
                    let fresh = try await TranscriptService.shared.transcribeRange(
                        bvid: bv, cid: page.cid, start: window.start, end: window.end, singing: true, phase: phase)
                    print("    得到 \(fresh.count) 段：\(fresh.prefix(10).map { $0.text }.joined(separator: " / "))")
                    segments = LyricsResolver.mergeRetry(base: segments, fresh: fresh, window: window)
                }
                var relaxed: [Int: (start: Double, end: Double)] = [:]
                for w in LyricsResolver.unresolvedWindows(result, songs: songs, duration: Double(page.duration)) {
                    if let i = songs.firstIndex(where: { $0.title == w.title }) { relaxed[i] = (w.start, w.end) }
                }
                result = CollectionAligner.align(transcript: segments, songs: songs, hints: relaxed)
            }
            let inferred = CollectionAligner.inferredPlacements(result, songs: songs, duration: Double(page.duration))
            if !inferred.isEmpty {
                print("  按位置推断：\(inferred.map { "《\(songs[$0.songIndex].title)》 \(Int($0.start))-\(Int($0.end))" }.joined(separator: "，"))")
                result = CollectionAligner.compose(placements: result.placements + inferred, transcript: segments, songs: songs)
            }
            for p in result.placements {
                let title = query.songList[p.songIndex]
                print(String(format: "  [%6.1f - %6.1f] 《%@》 偏移 %.1f 对上 %d 行 置信 %.2f", p.start, p.end, title, p.offset, p.matchedLines, p.score))
            }
            if let lyric = songs.first?.lyric { print("示例歌词行：\(lyric.lines.prefix(6).map { String(format: "%.1f %@", $0.start, $0.text) }.joined(separator: " | "))") }
            print("合并后 \(result.lines.count) 行")
            writeJSON(segments, "segments.json")
            writeJSON(result.lines, "merged_lines.json")
            return 0
        } catch {
            print("失败：\(error.localizedDescription)")
            return 1
        }
    }

    private static func mergeSubtitles(_ a: [String]) async -> Int32 {
        let duration = double(a, 3)
        var job = TranscriptService.Job(bvid: a[0], cid: int(a, 1), duration: duration, priorityTime: 0, singing: false)
        job.allowCache = true
        guard let asr = TranscriptService.shared.cached(job: job) else {
            print("没有缓存的本机识别结果")
            return 1
        }
        do {
            let lines = try JSONDecoder().decode([LyricLine].self, from: Data(contentsOf: URL(fileURLWithPath: a[2])))
            let cc = Lyric(lines: lines, instrumental: false, source: "B站字幕", title: "t", artist: "a")
            let stats = LyricsResolver.subtitleWindows(cc: cc, asr: asr, duration: duration)
            for (w, st) in stats.enumerated() where w < 28 {
                print(String(format: "  %4d-%4d  B站 %3d 字  本机 %3d 字  相似 %.2f  胡话=%d 英文=%.1f", w * 30, w * 30 + 30, st.ccChars, st.asrChars, st.similarity, st.asrLoopy ? 1 : 0, st.asrLatin))
            }
            let merged = LyricsResolver.mergeVerifiedSubtitles(cc: cc, asr: asr, duration: duration, fallbackSource: "语音识别字幕")
            print("合并结果：\(merged.source)，\(merged.lines.count) 行")
            for line in merged.lines where (200...260).contains(Int(line.start)) || (440...470).contains(Int(line.start)) {
                print(String(format: "   [%6.1f] %@", line.start, line.text))
            }
            return 0
        } catch {
            print("失败：\(error.localizedDescription)")
            return 1
        }
    }

    /// 每条字幕轨道会写到输出目录的 cc_<语言>.json（给 --merge 用）；环境变量 BL_FROM 指定从第几秒开始打印样例
    private static func listSubtitles(_ a: [String], _ arguments: [String]) async -> Int32 {
        let durationValue = double(a, 2)
        let singingFlag = arguments.contains("--sing")
        let sampleStart = Double(ProcessInfo.processInfo.environment["BL_FROM"] ?? "") ?? 0
        guard let subs = try? await BiliAPI.subtitles(bvid: a[0], cid: int(a, 1)) else {
            print("取不到字幕列表")
            return 1
        }
        for sub in subs {
            let body = (try? await BiliAPI.subtitleBody(sub)) ?? []
            let lyric = LRCParser.parseSubtitleBody(body, source: "B站字幕", title: "", artist: "")
            writeJSON(lyric.lines, "cc_\(sub.lan).json")
            let gaps = LyricsResolver.subtitleGaps(in: lyric, duration: durationValue, singing: singingFlag)
            print("  lan=\(sub.lan) doc=\(sub.lanDoc) 行数=\(lyric.lines.count) 有效=\(lyric.meaningfulLineCount) 首行=\(lyric.lines.first?.text.prefix(20) ?? "") 空缺段=\(gaps.map { "\(Int($0.start))-\(Int($0.end))" })")
            for line in lyric.lines where line.start >= sampleStart && line.start < sampleStart + 40 {
                print(String(format: "      [%6.1f] %@", line.start, line.text))
            }
        }
        return 0
    }

    private static func listAudioURLs(_ a: [String]) async -> Int32 {
        do {
            let candidates = try await BiliAPI.audioStreamCandidates(bvid: a[0], cid: int(a, 1))
            let url = outputDirectory.appendingPathComponent("urls.txt")
            try candidates.map { $0.absoluteString }.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            print("候选地址 \(candidates.count) 个，已写入 \(url.path)")
            return 0
        } catch {
            print("失败：\(error.localizedDescription)")
            return 1
        }
    }

    // MARK: - 完整匹配 / 下载

    /// 打印进度、来源、用时和运行日志。缓存目录每次清空，相当于"第一次打开这个视频"
    private static func resolveFull(_ a: [String]) async -> Int32 {
        let bv = a[0]
        let page = a.count > 1 ? (Int(a[1]) ?? 1) : 1
        var state = PlaybackState()
        state.url = "https://www.bilibili.com/video/\(bv)/?p=\(page)"
        state.bvid = bv
        state.page = page
        state.noVideo = false
        let storeDirectory = outputDirectory.appendingPathComponent("emptystore", isDirectory: true)
        try? FileManager.default.removeItem(at: storeDirectory)
        let t0 = Date()
        let outcome = await LyricsResolver.resolve(state: state, store: LyricsStore(directory: storeDirectory)) { p in
            if let s = p.status { print("  进度: \(s)  行数=\(p.lyric?.lines.count ?? 0)") } else if let l = p.lyric { print("  部分: 行数=\(l.lines.count) 来源=\(l.source)") }
        }
        print("结果: 来源=\(outcome.lyric?.source ?? "无") 行数=\(outcome.lyric?.lines.count ?? 0) 备注=\(outcome.note ?? "") 用时=\(String(format: "%.1f", Date().timeIntervalSince(t0))) 秒")
        for l in outcome.lyric?.lines.prefix(8) ?? [] { print(String(format: "   [%7.1f] %@", l.start, l.text)) }
        for l in AppLog.recent.suffix(6) { print("   log: \(l)") }
        return 0
    }

    private static func download(_ a: [String]) async -> Int32 {
        guard let url = URL(string: a[0]) else {
            print("网址无效：\(a[0])")
            return 1
        }
        let t0 = Date()
        do {
            let temp = try await ModelDownloader.shared.download(url) { p in
                if Int(p * 100) % 20 == 0 { print(String(format: "进度 %.0f%%", p * 100)) }
            }
            try? FileManager.default.removeItem(atPath: a[1])
            try FileManager.default.moveItem(at: temp, to: URL(fileURLWithPath: a[1]))
            let size = (try? FileManager.default.attributesOfItem(atPath: a[1])[.size] as? Int) ?? 0
            print("下载完成：\(size) 字节，用时 \(String(format: "%.1f", Date().timeIntervalSince(t0))) 秒")
            return 0
        } catch {
            print("失败：\(error.localizedDescription)")
            return 1
        }
    }
}
