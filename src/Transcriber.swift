import Foundation
import AVFoundation

/// 一段识别出的文字及时间（秒）。
struct ASRSegment: Codable, Equatable {
    var start: Double
    var end: Double
    var text: String
}

enum ASRError: LocalizedError {
    case modelMissing(String)
    case modelLoadFailed(String)
    case decodeFailed(String)
    case cancelled
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .modelMissing(let p): return "识别模型不存在：\(p)"
        case .modelLoadFailed(let p): return "识别模型加载失败：\(p)"
        case .decodeFailed(let m): return "音频解码失败：\(m)"
        case .cancelled: return "已取消"
        case .failed(let m): return m
        }
    }

    /// 只是还没下载语音识别模型（不是识别出错）：界面据此引导去下载
    var isModelMissing: Bool {
        if case .modelMissing = self { return true }
        return false
    }
}

/// 回调上下文（通过 user_data 传给 C 回调）。
final class ASRCallbackBox {
    var onSegment: ((ASRSegment) -> Void)?
    var onProgress: ((Int) -> Void)?
    var cancelled = false
}

/// 本地语音识别引擎（whisper.cpp，Apple Silicon 走 Metal）。识别完全在本机完成，不上传任何数据。
final class WhisperEngine {
    static let shared = WhisperEngine()

    /// 模型存放目录：~/Library/Application Support/BiliLyrics/models/
    /// 调试时可用环境变量 BL_MODELS_DIR 换成别的目录（比如测"还没有下载模型"的情况）。
    static var modelsDirectory: URL {
        if let p = ProcessInfo.processInfo.environment["BL_MODELS_DIR"] { return URL(fileURLWithPath: p, isDirectory: true) }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("BiliLyrics/models", isDirectory: true)
    }

    /// 可用模型（按优先级）。turbo 又快又准，small 体积小。
    static let modelCandidates = ["ggml-large-v3-turbo", "ggml-small"]

    /// 模型下载地址（hf-mirror 国内镜像，失败时回退官方地址）。
    static func modelDownloadURLs(_ name: String) -> [URL] {
        [
            "https://hf-mirror.com/ggerganov/whisper.cpp/resolve/main/\(name).bin",
            "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(name).bin",
        ].compactMap { URL(string: $0) }
    }

    /// 当前可用的最优模型路径；都没有则返回 nil。
    static func availableModel() -> String? {
        for name in modelCandidates {
            let p = modelsDirectory.appendingPathComponent("\(name).bin").path
            if FileManager.default.fileExists(atPath: p) { return p }
        }
        return nil
    }

    /// 确保有可用的模型；没有就下载（默认下载 turbo 模型，约 1.6 GB）。
    /// - Parameter progress: 下载进度 0~1（任意线程）
    static func ensureModel(progress: @escaping (Double) -> Void) async throws -> String {
        if let path = availableModel() { return path }
        let name = modelCandidates[0]
        try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        let dest = modelsDirectory.appendingPathComponent("\(name).bin")
        var lastError: Error?
        for url in modelDownloadURLs(name) {
            do {
                let temp = try await ModelDownloader.shared.download(url, progress: progress)
                let size = (try? FileManager.default.attributesOfItem(atPath: temp.path)[.size] as? Int) ?? 0
                guard size > 100_000_000 else { throw ASRError.failed("下载的模型文件不完整") }
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: temp, to: dest)
                return dest.path
            } catch {
                lastError = error
            }
        }
        throw lastError ?? ASRError.failed("模型下载失败")
    }

    private var ctx: OpaquePointer?
    private var loadedPath: String?
    private let lock = NSLock()
    private let boxLock = NSLock()
    private var activeBox: ASRCallbackBox?

    private func context(modelPath: String) throws -> OpaquePointer {
        if let ctx, loadedPath == modelPath { return ctx }
        if let old = ctx { whisper_free(old); ctx = nil; loadedPath = nil }
        guard FileManager.default.fileExists(atPath: modelPath) else { throw ASRError.modelMissing(modelPath) }
        var cparams = whisper_context_default_params()
        cparams.use_gpu = true
        if ProcessInfo.processInfo.environment["BL_FA"] == "1" { cparams.flash_attn = true }
        guard let c = whisper_init_from_file_with_params(modelPath, cparams) else {
            throw ASRError.modelLoadFailed((modelPath as NSString).lastPathComponent)
        }
        ctx = c
        loadedPath = modelPath
        return c
    }

    /// 释放模型占用的内存。
    func unload() {
        lock.lock()
        if let c = ctx { whisper_free(c) }
        ctx = nil
        loadedPath = nil
        lock.unlock()
    }

    /// 空闲时释放模型（转写过程持有锁，拿得到锁就说明空闲）。
    func unloadIfIdle() {
        guard lock.try() else { return }
        if let c = ctx { whisper_free(c) }
        ctx = nil
        loadedPath = nil
        lock.unlock()
    }

    var isModelLoaded: Bool {
        lock.lock(); defer { lock.unlock() }
        return ctx != nil
    }

    /// 取消正在进行的转写（在下一个处理窗口开始前生效）。
    func cancel() {
        boxLock.lock(); defer { boxLock.unlock() }
        activeBox?.cancelled = true
    }

    /// 转写 16kHz 单声道 PCM。
    /// - Parameters:
    ///   - singing: 内容是唱歌时放宽非语音过滤，允许识别带旋律的人声
    ///   - offsetSeconds / maxSeconds: 只处理音频的某个范围（maxSeconds 为 0 表示到结尾）
    ///   - onSegment: 每识别出一段就回调一次（按时间顺序）
    func transcribe(samples: [Float], modelPath: String, language: String = "zh", singing: Bool = false,
                    offsetSeconds: Double = 0, maxSeconds: Double = 0,
                    onSegment: @escaping (ASRSegment) -> Void, onProgress: ((Int) -> Void)? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        let c = try context(modelPath: modelPath)
        let box = ASRCallbackBox()
        box.onSegment = onSegment
        box.onProgress = onProgress
        boxLock.lock(); activeBox = box; boxLock.unlock()
        defer { boxLock.lock(); if activeBox === box { activeBox = nil }; boxLock.unlock() }

        let langC = strdup(ProcessInfo.processInfo.environment["BL_LANG"] ?? language)!
        let promptC = strdup("以下是普通话的句子，使用简体中文。")!
        defer { free(langC); free(promptC) }
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.n_threads = Int32(max(4, min(10, ProcessInfo.processInfo.activeProcessorCount)))
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        params.print_special = false
        params.translate = false
        params.no_timestamps = false
        // 不把上一段的识别结果当作提示词带进下一段：唱歌时模型容易把幻觉（重复的无关句子）
        // 一路带下去，甚至吞掉整首歌。关掉后每段独立识别，稳得多。
        params.no_context = true
        // 调试/实验用环境变量开关（平时不设置）
        let env = ProcessInfo.processInfo.environment
        if let v = env["BL_NST"] { params.suppress_nst = (v == "1") } else { params.suppress_nst = !singing }
        if env["BL_NOCTX"] == "0" { params.no_context = false }
        if let v = env["BL_NSPCH"], let f = Float(v) { params.no_speech_thold = f }
        if let v = env["BL_LOGLP"], let f = Float(v) { params.logprob_thold = f }
        params.language = UnsafePointer(langC)
        params.detect_language = false
        // 用简体中文提示词引导模型输出简体并加标点
        params.initial_prompt = UnsafePointer(promptC)
        params.offset_ms = Int32(offsetSeconds * 1000)
        params.duration_ms = maxSeconds > 0 ? Int32(maxSeconds * 1000) : 0
        params.max_len = 60          // 每段最多字符数，超出会切分
        params.split_on_word = true  // 在词边界切分，字幕更短
        params.new_segment_callback = { ctx, _, nNew, userData in
            guard let ctx, let userData else { return }
            let box = Unmanaged<ASRCallbackBox>.fromOpaque(userData).takeUnretainedValue()
            let total = Int(whisper_full_n_segments(ctx))
            for i in (total - Int(nNew))..<total {
                let t0 = Double(whisper_full_get_segment_t0(ctx, Int32(i))) / 100.0
                let t1 = Double(whisper_full_get_segment_t1(ctx, Int32(i))) / 100.0
                let s = String(cString: whisper_full_get_segment_text(ctx, Int32(i)))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { box.onSegment?(ASRSegment(start: t0, end: t1, text: s)) }
            }
        }
        params.new_segment_callback_user_data = Unmanaged.passUnretained(box).toOpaque()
        params.progress_callback = { _, _, progress, userData in
            guard let userData else { return }
            Unmanaged<ASRCallbackBox>.fromOpaque(userData).takeUnretainedValue().onProgress?(Int(progress))
        }
        params.progress_callback_user_data = Unmanaged.passUnretained(box).toOpaque()
        params.encoder_begin_callback = { _, _, userData in
            guard let userData else { return true }
            return !Unmanaged<ASRCallbackBox>.fromOpaque(userData).takeUnretainedValue().cancelled
        }
        params.encoder_begin_callback_user_data = Unmanaged.passUnretained(box).toOpaque()

        let rc = samples.withUnsafeBufferPointer { buf in
            whisper_full(c, params, buf.baseAddress!, Int32(buf.count))
        }
        if rc != 0 {
            throw box.cancelled ? ASRError.cancelled : ASRError.failed("语音识别失败(code=\(rc))")
        }
    }
}

/// 把音频文件（B 站的 m4s 分段音频、mp4/m4a/mp3/wav…）解码成 16kHz 单声道 Float32。
enum AudioDecoder {
    static func decodeMono16k(url: URL) throws -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first else {
            throw ASRError.decodeFailed("文件里没有音轨")
        }
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw ASRError.decodeFailed(error.localizedDescription) }

        var srcRate = 44100.0
        var srcChannels = 2
        if let desc = track.formatDescriptions.first {
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc as! CMAudioFormatDescription)
            if let asbd = asbd, asbd.pointee.mSampleRate > 0 {
                srcRate = asbd.pointee.mSampleRate
                srcChannels = max(1, Int(asbd.pointee.mChannelsPerFrame))
            }
        }
        // 第一段：让 AVAssetReader 输出 16 位整数 PCM（原采样率/声道）
        let srcFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: srcRate,
                                      channels: AVAudioChannelCount(srcChannels), interleaved: true)!
        let dstFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        guard let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else {
            throw ASRError.decodeFailed("无法创建格式转换器")
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        guard reader.startReading() else {
            throw ASRError.decodeFailed(reader.error?.localizedDescription ?? "无法开始读取音频")
        }

        // 第二段：转成 16kHz 单声道浮点
        let chunkFrames = Int(srcRate * 20)   // 每凑够 20 秒转换一次
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(chunkFrames + 8192)),
              let outBuf = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: AVAudioFrameCount(16000 * 24)),
              let inPtr = inBuf.int16ChannelData?[0] else {
            throw ASRError.decodeFailed("无法创建音频缓冲区")
        }
        var result: [Float] = []
        var filled = 0

        func flush(last: Bool) throws {
            inBuf.frameLength = AVAudioFrameCount(filled)
            var fed = false
            var convError: NSError?
            let status = converter.convert(to: outBuf, error: &convError) { _, outStatus in
                if !fed, inBuf.frameLength > 0 {
                    fed = true
                    outStatus.pointee = .haveData
                    return inBuf
                }
                outStatus.pointee = last ? .endOfStream : .noDataNow
                return nil
            }
            if let e = convError { throw ASRError.decodeFailed(e.localizedDescription) }
            if outBuf.frameLength > 0, let p = outBuf.floatChannelData?[0] {
                result.append(contentsOf: UnsafeBufferPointer(start: p, count: Int(outBuf.frameLength)))
            }
            if status == .error { throw ASRError.decodeFailed("格式转换失败") }
            filled = 0
        }

        while let sb = output.copyNextSampleBuffer() {
            var list = AudioBufferList()
            var block: CMBlockBuffer?
            let st = withUnsafeMutableBytes(of: &list) { ptr in
                CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                    sb, bufferListSizeNeededOut: nil,
                    bufferListOut: ptr.baseAddress?.assumingMemoryBound(to: AudioBufferList.self),
                    bufferListSize: MemoryLayout<AudioBufferList>.stride,
                    blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &block)
            }
            guard st == noErr, let data = list.mBuffers.mData else { continue }
            let frames = Int(list.mBuffers.mDataByteSize) / (srcChannels * 2)
            if filled + frames > chunkFrames { try flush(last: false) }
            let src = data.assumingMemoryBound(to: Int16.self)
            inPtr.advanced(by: filled * srcChannels).update(from: src, count: frames * srcChannels)
            filled += frames
        }
        try flush(last: true)
        if reader.status == .failed {
            throw ASRError.decodeFailed(reader.error?.localizedDescription ?? "读取音频失败")
        }
        return result
    }
}

/// 带进度的文件下载（用于下载语音识别模型）。
final class ModelDownloader: NSObject, URLSessionDownloadDelegate {
    static let shared = ModelDownloader()
    private var session: URLSession!
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var progress: ((Double) -> Void)?

    override init() {
        super.init()
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 24 * 3600
        cfg.httpAdditionalHeaders = ["User-Agent": HTTP.userAgent]
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }

    func download(_ url: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        try await withCheckedThrowingContinuation { c in
            lock.lock()
            // 同一时间只下一个
            if continuation != nil {
                lock.unlock()
                c.resume(throwing: ASRError.failed("已有下载任务在进行"))
                return
            }
            continuation = c
            self.progress = progress
            lock.unlock()
            session.downloadTask(with: url).resume()
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        lock.lock()
        let c = continuation
        continuation = nil
        progress = nil
        lock.unlock()
        c?.resume(with: result)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        lock.lock(); let p = progress; lock.unlock()
        p?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            finish(.failure(ASRError.failed("下载失败(HTTP \(status))")))
            return
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("bili_model_\(UUID().uuidString).bin")
        do {
            try FileManager.default.moveItem(at: location, to: tmp)
            finish(.success(tmp))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }
}
