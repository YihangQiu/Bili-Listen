import Foundation
import AVFoundation

/// 字幕/歌词的本地语音识别服务：取音频 → 解码 → 分段识别 → 清洗 → 缓存。
final class TranscriptService {
    static let shared = TranscriptService()

    struct Job {
        let bvid: String
        let cid: Int
        let duration: Double
        /// 优先识别这个时间点附近的内容
        let priorityTime: Double
        let singing: Bool
        /// 只转写一部分时（测试用）不读写缓存
        var allowCache = true
    }

    static let chunkSeconds: Double = 300       // 每段识别 5 分钟（缓存以段为单位）
    static let overlapSeconds: Double = 3
    /// 当前播放位置所在的段再切成 100 秒的小块，尽快显示
    static let priorityPieceSeconds: Double = 100

    /// 识别到一半的缓存（换视频再回来可以接着做）
    private struct CacheFile: Codable {
        /// 识别参数变了就加 1，旧的缓存自动作废
        var version = 2
        var chunk: Double
        var total: Double
        var complete: Bool
        var results: [String: [ASRSegment]]
    }

    private let queue = DispatchQueue(label: "bililyrics.transcriber", qos: .userInitiated)
    private let lock = NSLock()
    private var generationValue = 0
    private var priorityValue: Double = 0
    /// 刚解码过的音频，供"换一种切法重新识别"复用，换视频时释放
    private var decodedAudio: (key: String, samples: [Float])?

    private func decodedSamples(forKey key: String) -> [Float]? {
        lock.lock(); defer { lock.unlock() }
        return decodedAudio?.key == key ? decodedAudio?.samples : nil
    }

    private func storeDecodedSamples(_ key: String, _ samples: [Float]) {
        lock.lock(); decodedAudio = (key, samples); lock.unlock()
    }

    private var currentGeneration: Int {
        lock.lock(); defer { lock.unlock() }
        return generationValue
    }

    private var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("BiliLyrics/asr", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func cacheURL(bvid: String, cid: Int, singing: Bool) -> URL? {
        guard let model = WhisperEngine.availableModel() else { return nil }
        let name = (model as NSString).lastPathComponent
        return cacheDirectory.appendingPathComponent("\(bvid)_\(cid)_\(singing ? "sing" : "talk")_\(name).json")
    }

    private func loadCache(job: Job) -> CacheFile? {
        guard let url = cacheURL(bvid: job.bvid, cid: job.cid, singing: job.singing),
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(CacheFile.self, from: data) else { return nil }
        return file
    }

    /// 已缓存的完整转写结果。
    func cached(job: Job) -> [ASRSegment]? {
        let file = loadCache(job: job)
        guard let file, file.complete, file.version == 2, !file.results.isEmpty else { return nil }
        return TranscriptCleaner.clean(allSegments(file))
    }

    private func allSegments(_ file: CacheFile) -> [ASRSegment] {
        file.results.keys.sorted { (Int($0) ?? 0) < (Int($1) ?? 0) }
            .flatMap { file.results[$0] ?? [] }
            .sorted { $0.start < $1.start }
    }

    /// 取得整段视频的转写。先识别 `priorityTime` 附近的片段，再依次识别其余部分。
    /// - Parameters:
    ///   - onProgress: (已识别秒数, 总秒数, 状态文字)（主线程）
    ///   - onUpdate: 每有新片段就回调当前的合并结果（主线程）
    @discardableResult
    func transcribe(job: Job,
                    onProgress: @escaping (Double, Double, String) -> Void,
                    onUpdate: @escaping ([ASRSegment]) -> Void) async throws -> [ASRSegment] {
        if job.allowCache, let cached = cached(job: job) {
            await MainActor.run { onUpdate(cached) }
            return cached
        }
        guard let model = WhisperEngine.availableModel() else {
            throw ASRError.modelMissing("语音识别模型")
        }
        let generation = begin()
        let audioKey = "\(job.bvid)_\(job.cid)"
        updatePriority(job.priorityTime)
        let checkCancel: () throws -> Void = { [weak self] in
            guard let self, self.currentGeneration == generation else { throw ASRError.cancelled }
        }
        try checkCancel()

        // 1. 取音频（刚解码过就复用）  2. 解码  3. 分段识别（后台线程）
        if decodedSamples(forKey: audioKey) == nil {
            await MainActor.run { onProgress(0, job.duration, "正在获取视频音频…") }
        }
        try checkCancel()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else { return }
                var finished = false
                let finish: (Result<[ASRSegment], Error>) -> Void = { result in
                    guard !finished else { return }
                    finished = true
                    continuation.resume(with: result)
                }
                do {
                    var samples: [Float]
                    if let cached = self.decodedSamples(forKey: audioKey) {
                        samples = cached
                    } else {
                        let audio = try self.awaitDownload(job.bvid, job.cid)
                        defer { try? FileManager.default.removeItem(at: audio) }
                        samples = try AudioDecoder.decodeMono16k(url: audio)
                    }
                    self.storeDecodedSamples(audioKey, samples)
                    guard self.currentGeneration == generation else { finish(.failure(ASRError.cancelled)); return }
                    let audioSeconds = Double(samples.count) / 16000
                    let total = max(min(job.duration, audioSeconds > 30 ? audioSeconds : job.duration), 1)

                    let chunk = TranscriptService.chunkSeconds
                    let overlap = TranscriptService.overlapSeconds
                    let starts = stride(from: 0.0, to: total, by: chunk).map { $0 }
                    let chunkCount = max(1, starts.count)

                    // 上次做到一半的结果接着用
                    var results: [Int: [ASRSegment]] = [:]
                    var cache = CacheFile(chunk: chunk, total: total, complete: false, results: [:])
                    if job.allowCache, let saved = self.loadCache(job: job), saved.version == 2, saved.chunk == chunk,
                       abs(saved.total - total) < chunk / 2 {
                        cache = saved
                        for (k, v) in saved.results { if let i = Int(k), !v.isEmpty { results[i] = v } }
                    }

                    // 工作清单：当前播放位置所在的段切成小块，其余整段
                    struct Piece { let chunk: Int; let start: Double; let end: Double }
                    var pending: [Piece] = []
                    let priorityChunk = min(chunkCount - 1, max(0, Int(job.priorityTime / chunk)))
                    for i in 0..<chunkCount where results[i] == nil {
                        let s = starts[i], e = min(total, s + chunk)
                        let len = i == priorityChunk ? TranscriptService.priorityPieceSeconds : chunk
                        var p = s
                        while p < e - 0.5 {
                            let pe = min(e, p + len)
                            pending.append(Piece(chunk: i, start: p, end: pe))
                            p = pe
                        }
                    }

                    func mergeAll() -> [ASRSegment] {
                        var all: [ASRSegment] = []
                        for i in 0..<chunkCount { all.append(contentsOf: results[i] ?? []) }
                        return all.sorted { $0.start < $1.start }
                    }
                    func doneSeconds() -> Double {
                        results.keys.reduce(0.0) { $0 + min(chunk, total - starts[$1]) }
                    }
                    var pieceProgress = 0.0
                    var activePieceLength = 0.0
                    let label = "字幕"
                    func publish() {
                        let done = min(total, doneSeconds() + pieceProgress * activePieceLength)
                        let percent = min(99, Int(done / total * 100))
                        let status = "正在生成\(label)（\(percent)%）…"
                        let snapshot = TranscriptCleaner.clean(mergeAll())
                        DispatchQueue.main.async {
                            guard self.currentGeneration == generation else { return }
                            onProgress(done, total, status)
                            onUpdate(snapshot)
                        }
                    }
                    publish()

                    while !pending.isEmpty {
                        try checkCancel()
                        // 先做离当前播放位置最近的片段（往后优先），用户拖动进度条后会跟着变
                        self.lock.lock(); let priority = self.priorityValue; self.lock.unlock()
                        // 已经播过去的片段排后面，其余按离播放位置的距离排（正包含播放位置的距离为 0）
                        pending.sort { a, b in
                            func behind(_ p: Piece) -> Bool { p.end <= priority + 1 }
                            func distance(_ p: Piece) -> Double {
                                if priority < p.start { return p.start - priority }
                                if priority > p.end { return priority - p.end }
                                return 0
                            }
                            let fa = behind(a) ? 1 : 0, fb = behind(b) ? 1 : 0
                            if fa != fb { return fa < fb }
                            let da = distance(a), db = distance(b)
                            if da != db { return da < db }
                            return a.start < b.start
                        }
                        let piece = pending.removeFirst()
                        let lo = max(0, Int((piece.start - overlap) * 16000))
                        let hi = min(samples.count, Int((piece.end + overlap) * 16000))
                        guard hi - lo > 1600 else { continue }
                        let base = Double(lo) / 16000
                        activePieceLength = piece.end - piece.start
                        pieceProgress = 0
                        var collected: [ASRSegment] = []
                        try WhisperEngine.shared.transcribe(
                            samples: Array(samples[lo..<hi]), modelPath: model, singing: job.singing,
                            onSegment: { seg in
                                // 只保留中点落在本片段范围内的识别结果，避免重叠区重复
                                let s0 = seg.start + base, s1 = seg.end + base
                                if (s0 + s1) / 2 >= piece.start - 0.05, (s0 + s1) / 2 < piece.end {
                                    collected.append(ASRSegment(start: s0, end: s1, text: seg.text))
                                }
                            },
                            onProgress: { percent in
                                pieceProgress = Double(percent) / 100
                                if percent % 20 == 0 { publish() }
                            })
                        AppLog.note(String(format: "识别片段 %.0f-%.0f 秒：得到 %d 段", piece.start, piece.end, collected.count))
                        results[piece.chunk, default: []].append(contentsOf: collected)
                        results[piece.chunk]?.sort { $0.start < $1.start }
                        pieceProgress = 0
                        // 这一段全部做完才写入缓存
                        if !pending.contains(where: { $0.chunk == piece.chunk }) {
                            cache.results["\(piece.chunk)"] = results[piece.chunk] ?? []
                            if job.allowCache, let url = self.cacheURL(bvid: job.bvid, cid: job.cid, singing: job.singing) {
                                cache.total = total
                                if let data = try? JSONEncoder().encode(cache) { try? data.write(to: url, options: .atomic) }
                            }
                        }
                        publish()
                    }
                    let final = TranscriptCleaner.clean(mergeAll())
                    cache.complete = true
                    for i in 0..<chunkCount { cache.results["\(i)"] = results[i] ?? [] }
                    if job.allowCache, let url = self.cacheURL(bvid: job.bvid, cid: job.cid, singing: job.singing),
                       let data = try? JSONEncoder().encode(cache) {
                        try? data.write(to: url, options: .atomic)
                    }
                    WhisperEngine.shared.unloadIfIdle()
                    finish(.success(final))
                } catch {
                    WhisperEngine.shared.unloadIfIdle()
                    finish(.failure(error))
                }
            }
        }
    }

    /// 开始新任务：取消旧任务，返回本次任务的代号。
    private func begin() -> Int {
        cancelAll()
        lock.lock(); defer { lock.unlock() }
        generationValue += 1
        return generationValue
    }

    /// 取消当前任务（切换视频时调用）。
    func cancelAll() {
        lock.lock()
        generationValue += 1
        lock.unlock()
        WhisperEngine.shared.cancel()
        lock.lock(); decodedAudio = nil; lock.unlock()
    }

    /// 用另一种分窗方式（把识别窗口整体错开 `phase` 秒）重新识别一段时间。
    /// 模型每 30 秒切一块，块边界正好落在间奏/前奏上时容易整段"胡说"，换个切法往往就正常了。
    /// 返回这段时间里的识别结果（已清洗）。
    func transcribeRange(bvid: String, cid: Int, start: Double, end: Double, singing: Bool, phase: Double) async throws -> [ASRSegment] {
        guard let model = WhisperEngine.availableModel() else { throw ASRError.modelMissing("语音识别模型") }
        let generation = currentGeneration
        let key = "\(bvid)_\(cid)"
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else { return }
                var finished = false
                let finish: (Result<[ASRSegment], Error>) -> Void = { result in
                    guard !finished else { return }
                    finished = true
                    continuation.resume(with: result)
                }
                guard self.currentGeneration == generation else { finish(.failure(ASRError.cancelled)); return }
                do {
                    // 优先复用刚解码的音频；没有就重新下载解码
                    var samples: [Float]
                    if let cached = self.decodedSamples(forKey: key) {
                        samples = cached
                    } else {
                        let audio = try self.awaitDownload(bvid, cid)
                        defer { try? FileManager.default.removeItem(at: audio) }
                        samples = try AudioDecoder.decodeMono16k(url: audio)
                    }
                    self.storeDecodedSamples(key, samples)
                    // 让识别窗口从 phase 的整数倍处开始切
                    let period = 30.0
                    var sliceStart = start - (start - phase).truncatingRemainder(dividingBy: period)
                    if sliceStart > start { sliceStart -= period }
                    sliceStart = max(0, sliceStart)
                    let sliceEnd = min(Double(samples.count) / 16000, end + TranscriptService.overlapSeconds)
                    let lo = Int(sliceStart * 16000), hi = Int(sliceEnd * 16000)
                    guard hi - lo > 1600 else { finish(.success([])); return }
                    var collected: [ASRSegment] = []
                    try WhisperEngine.shared.transcribe(
                        samples: Array(samples[lo..<hi]), modelPath: model, singing: singing,
                        onSegment: { seg in
                            let s0 = seg.start + sliceStart, s1 = seg.end + sliceStart
                            if (s0 + s1) / 2 >= start - 1, (s0 + s1) / 2 < end + 1 {
                                collected.append(ASRSegment(start: s0, end: s1, text: seg.text))
                            }
                        })
                    guard self.currentGeneration == generation else { finish(.failure(ASRError.cancelled)); return }
                    finish(.success(TranscriptCleaner.clean(collected)))
                } catch {
                    finish(.failure(error))
                }
            }
        }
    }

    /// 用户拖动了进度条：接下来优先识别这个时间点附近的内容。
    func updatePriority(_ time: Double) {
        lock.lock(); priorityValue = time; lock.unlock()
    }

    /// 当前应优先处理的播放位置
    var priorityTime: Double {
        lock.lock(); defer { lock.unlock() }
        return priorityValue
    }

    /// 专门用于下载音频的会话：文件较大，超时要放宽。
    private static let downloadSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.applyDirectConnection()
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 900
        cfg.httpAdditionalHeaders = [
            "User-Agent": HTTP.userAgent,
            "Accept": "*/*",
            "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
        ]
        return URLSession(configuration: cfg)
    }()

    /// 下载音频的同步包装（只在 queue 线程里用）。
    private func awaitDownload(_ bvid: String, _ cid: Int) throws -> URL {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<URL, Error> = .failure(ASRError.failed("音频下载失败"))
        Task {
            do { let url = try await downloadAudio(bvid: bvid, cid: cid); result = .success(url) }
            catch { result = .failure(error) }
            semaphore.signal()
        }
        semaphore.wait()
        return try result.get()
    }

    /// 通过 B 站播放地址接口拿到纯音频流并下载到临时文件。
    /// 注意：B 站 CDN 只接受带 Range 头的请求（与网页播放器一致），否则返回 403；
    /// 主地址失败时换备用地址，全部失败则刷新地址重试一次。
    func downloadAudio(bvid: String, cid: Int) async throws -> URL {
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("bili_asr_\(bvid)_\(cid).m4a")
        try? FileManager.default.removeItem(at: dest)
        var lastError: Error = ASRError.failed("音频下载失败")
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 4_000_000_000) }
            let candidates = try await BiliAPI.audioStreamCandidates(bvid: bvid, cid: cid)
            guard !candidates.isEmpty else { throw ASRError.failed("没有可用的音频流") }
            for url in candidates {
                var req = URLRequest(url: url)
                req.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
                req.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
                req.setValue("bytes=0-", forHTTPHeaderField: "Range")
                let (temp, resp): (URL, URLResponse)
                do { (temp, resp) = try await TranscriptService.downloadSession.download(for: req) }
                catch { lastError = ASRError.failed("音频下载失败(\(error.localizedDescription))"); continue }
                guard let http = resp as? HTTPURLResponse else { try? FileManager.default.removeItem(at: temp); continue }
                if (200..<300).contains(http.statusCode),
                   let size = try? FileManager.default.attributesOfItem(atPath: temp.path)[.size] as? Int, size > 10_000 {
                    try? FileManager.default.removeItem(at: dest)
                    do { try FileManager.default.moveItem(at: temp, to: dest); return dest }
                    catch { lastError = ASRError.failed("音频保存失败(\(error.localizedDescription))"); continue }
                }
                try? FileManager.default.removeItem(at: temp)
                lastError = ASRError.failed("音频下载失败(HTTP \(http.statusCode))")
            }
        }
        throw lastError
    }
}

/// 识别结果的清洗：去掉幻觉重复、按标点切成适合显示的短句、合并过短片段。
enum TranscriptCleaner {
    private static let clauseSeparators: Set<Character> = ["，", "。", "！", "？", "；", "：", ",", ".", "!", "?", ";", ":", "、"]
    private static let trailingPunct: Set<Character> = ["，", "。", "！", "？", "；", "：", ",", ".", "!", "?", ";", ":", " ", "、", "”", "』", "\""]

    static func normalize(_ s: String) -> String {
        s.unicodeScalars.filter { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) }
            .map(String.init).joined().lowercased()
    }

    /// 把长段按标点切成短句，时间按字数比例分配。
    static func splitLong(_ segs: [ASRSegment]) -> [ASRSegment] {
        var out: [ASRSegment] = []
        for seg in segs {
            let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            // 只有在句子较长时才切分
            if text.count <= 22 || !text.contains(where: { clauseSeparators.contains($0) }) {
                out.append(seg)
                continue
            }
            var clauses: [String] = []
            var current = ""
            for ch in text {
                current.append(ch)
                if clauseSeparators.contains(ch) { clauses.append(current); current = "" }
            }
            if !current.isEmpty { clauses.append(current) }
            // 把太短的片段并到前一句
            var mergedClauses: [String] = []
            for c in clauses {
                let core = c.filter { !clauseSeparators.contains($0) && !$0.isWhitespace }
                if !mergedClauses.isEmpty, core.count < 6 {
                    mergedClauses[mergedClauses.count - 1].append(c)
                } else {
                    mergedClauses.append(c)
                }
            }
            let totalUnits = mergedClauses.map({ $0.filter { !$0.isWhitespace }.count }).reduce(0, +)
            guard totalUnits > 0 else { out.append(seg); continue }
            var t = seg.start
            for c in mergedClauses {
                let units = c.filter { !$0.isWhitespace }.count
                let d = (seg.end - seg.start) * Double(units) / Double(totalUnits)
                let s = c.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { out.append(ASRSegment(start: t, end: t + d, text: s)) }
                t += d
            }
        }
        return out
    }

    /// 模型的"口头禅"式幻觉：前奏/间奏里常冒出来的固定句子。
    static func isHallucination(_ text: String) -> Bool {
        if LRCParser.isCreditLine(text) { return true }
        let t = text.lowercased().filter { !$0.isWhitespace }
        for w in ["zitherharp", "amara.org", "请不吝点赞", "打赏小铃铛", "谢谢观看", "字幕由amara"] where t.contains(w) {
            return true
        }
        return false
    }

    static func clean(_ segments: [ASRSegment]) -> [ASRSegment] {
        // 0. 去掉模型幻觉出来的固定句子
        var segs = segments.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isHallucination($0.text) }
        // 1. 去掉幻觉重复：连续 ≥3 个内容相同（且都很短）的片段
        var kept: [ASRSegment] = []
        var i = 0
        while i < segs.count {
            let norm = normalize(segs[i].text)
            var j = i
            while j + 1 < segs.count, normalize(segs[j + 1].text) == norm { j += 1 }
            let run = Array(segs[i...j])
            if (j > i + 1 && run.allSatisfy { $0.end - $0.start < 2.5 }) || run.count >= 5 {
                i = j + 1
                continue
            }
            // 真实的重复句最多保留连续 2 次
            kept.append(contentsOf: run.prefix(2))
            i = j + 1
        }
        segs = kept

        // 1b. 变着花样重复的胡话（"我们的组织。需要更多的。/ 我们的组织。/ …"）：
        //     连续 3 段以上互为近似重复的，整串去掉
        kept = []
        var i2 = 0
        while i2 < segs.count {
            let a = normalize(segs[i2].text)
            var j = i2
            while j + 1 < segs.count {
                let b = normalize(segs[j + 1].text), prev = normalize(segs[j].text)
                let near = !a.isEmpty && !b.isEmpty && (abs(a.count - b.count) <= 6 && (a.contains(b) || b.contains(a))
                    || CollectionAligner.dice(CollectionAligner.bigrams(a), CollectionAligner.bigrams(b)) >= 0.6
                    || !prev.isEmpty && (prev.contains(b) || b.contains(prev)))
                if near { j += 1 } else { break }
            }
            if j > i2 + 1, (i2...j).allSatisfy({ segs[$0].end - segs[$0].start < 12 }) {
                i2 = j + 1
                continue
            }
            kept.append(segs[i2])
            i2 += 1
        }
        segs = kept

        // 2. 相邻片段的文字前后重叠（窗口边界重复）→ 去掉后一个的开头部分
        kept = []
        for seg in segs {
            let s = seg
            if let prev = kept.last {
                let a = normalize(prev.text), b = normalize(s.text)
                if !a.isEmpty, b.count >= 2, b.count <= a.count, a.hasSuffix(b) {
                    // 后一段完全重复前一段的结尾：短片段直接丢弃，长片段保留（真实复读）
                    if s.end - s.start < 2.0 || b.count < 6 { continue }
                }
            }
            kept.append(s)
        }
        segs = kept

        // 3. 按标点切短句
        segs = splitLong(segs)

        // 4. 合并过短的相邻片段（< 1.2 秒且 < 8 字）
        var out: [ASRSegment] = []
        for seg in segs {
            if var last = out.last, last.end - last.start < 1.2, last.text.count < 8,
               seg.start - last.end < 0.6 {
                last.text += seg.text
                last.end = seg.end
                out[out.count - 1] = last
            } else {
                out.append(seg)
            }
        }
        // 5. 去掉尾部标点、半角标点转全角，时间范围修正
        //    一句话只有几个字、却横跨十几秒的，是模型把起点提前了（前奏/间奏里常见）：
        //    按说话速度（约每字 0.5 秒）从结束时间往回推
        return out.map { s in
            var t = fixPunctuation(s.text)
            // 唱歌的字幕常带着音符符号（"♪ 已经听了100遍 ♪"），去掉
            while let last = t.last, trailingPunct.contains(last) || last == "♪" || last == "♫" { t.removeLast() }
            while let first = t.first, first == "♪" || first == "♫" || first == " " { t.removeFirst() }
            var start = s.start
            let expected = Double(max(t.count, 1)) * 0.5 + 1.0
            if s.end - start > max(6, expected * 2) { start = s.end - expected }
            return ASRSegment(start: start, end: max(s.end, start + 0.4), text: t)
        }
        .filter { normalize($0.text).count >= 1 }
    }

    private static let fullWidth: [Character: Character] = [",": "，", "?": "？", "!": "！", ";": "；", ":": "："]

    /// 识别结果里夹在中文之间的半角标点换成全角（"物理AI,麻烦" → "物理AI，麻烦"），英文单词之间的不动。
    static func fixPunctuation(_ text: String) -> String {
        let chars = Array(text)
        guard chars.contains(where: { $0.unicodeScalars.contains { $0.properties.isIdeographic } }),
              chars.contains(where: { fullWidth[$0] != nil }) else { return text }
        var out = ""
        for (i, ch) in chars.enumerated() {
            if let full = fullWidth[ch] {
                let prevCJK = i > 0 && chars[i - 1].unicodeScalars.contains { $0.properties.isIdeographic }
                let nextCJK = i + 1 < chars.count && chars[i + 1].unicodeScalars.contains { $0.properties.isIdeographic }
                if prevCJK || nextCJK { out.append(full); continue }
            }
            out.append(ch)
        }
        return out
    }

    /// 把识别结果转成可直接显示的"歌词"结构（无逐字时间）。
    static func asLyric(_ segments: [ASRSegment], source: String, title: String, artist: String) -> Lyric {
        Lyric(lines: segments.map { LyricLine(start: $0.start, end: $0.end, text: $0.text, translation: nil, words: nil) },
              instrumental: segments.isEmpty, source: source, title: title, artist: artist)
    }
}
