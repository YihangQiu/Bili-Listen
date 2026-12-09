import Foundation

struct BiliPage: Codable, Equatable {
    var page: Int
    var cid: Int
    var part: String
    var duration: Int
}

struct BiliVideoInfo: Codable, Equatable {
    var bvid: String
    var title: String
    var owner: String
    var pages: [BiliPage]
    var duration: Int
    var desc: String
    /// 视频分区编号（130、28、31 等是音乐区）
    var tid: Int = 0

    /// 音乐类分区（B 站的 tid）：3 音乐、28 原创音乐、31 翻唱、59 演奏、193 MV、29 音乐现场、
    /// 30 虚拟歌手、194 电音、243 乐评盘点、244 音乐教学、130 音乐综合
    static let musicCategories: Set<Int> = [3, 28, 31, 59, 193, 29, 30, 194, 243, 244, 130]

    var isMusicCategory: Bool { BiliVideoInfo.musicCategories.contains(tid) }

    func page(_ n: Int) -> BiliPage? {
        pages.first { $0.page == n } ?? (pages.indices.contains(n - 1) ? pages[n - 1] : pages.first)
    }
}

struct BiliSubtitle {
    var lan: String
    var lanDoc: String
    var url: String
}

/// 维护访问 B 站接口所需的 Cookie（buvid3 等）。没有 Cookie 时 B 站会返回 412 拦截。
enum BiliSession {
    private static var lastRefresh = Date.distantPast

    static func hasBuvid() -> Bool {
        (HTTPCookieStorage.shared.cookies ?? []).contains { $0.name == "buvid3" && $0.domain.hasSuffix("bilibili.com") }
    }

    /// 通过指纹接口获取 buvid3/buvid4 并写入共享 Cookie 存储。
    static func ensureCookies(force: Bool = false) async {
        if !force, hasBuvid() { return }
        if Date().timeIntervalSince(lastRefresh) < 5, hasBuvid() { return }
        lastRefresh = Date()
        guard let url = URL(string: "https://api.bilibili.com/x/frontend/finger/spi") else { return }
        guard let (data, _) = try? await HTTP.shared.session.data(from: url) else { return }
        let json = (try? JSON(data: data)) ?? .null
        let b3 = json["data"]["b_3"].stringValue
        let b4 = json["data"]["b_4"].stringValue
        guard !b3.isEmpty else { return }
        for (name, value) in [("buvid3", b3), ("buvid4", b4)] {
            let props: [HTTPCookiePropertyKey: Any] = [
                .domain: ".bilibili.com", .path: "/", .name: name, .value: value,
                .expires: Date().addingTimeInterval(365 * 86400),
            ]
            if let cookie = HTTPCookie(properties: props) { HTTPCookieStorage.shared.setCookie(cookie) }
        }
    }
}

/// 哔哩哔哩公开网页接口。
enum BiliAPI {
    private static let headers = ["Referer": "https://www.bilibili.com/", "Origin": "https://www.bilibili.com"]

    /// 带 412 自动重试的 JSON 请求。
    private static func getJSON(_ url: URL?) async throws -> JSON {
        guard let url else { throw HTTPError.badURL }
        await BiliSession.ensureCookies()
        do {
            return try await HTTP.shared.json(url, headers: headers)
        } catch HTTPError.http(412) {
            await BiliSession.ensureCookies(force: true)
            return try await HTTP.shared.json(url, headers: headers)
        }
    }

    static func videoInfo(bvid: String) async throws -> BiliVideoInfo {
        guard let url = HTTP.url("https://api.bilibili.com/x/web-interface/view", query: ["bvid": bvid]) else {
            throw HTTPError.badURL
        }
        let json = try await getJSON(url)
        guard json["code"].int == 0 else {
            let msg = json["message"].stringValue
            throw ProviderError.badResponse("获取视频信息失败：\(msg.isEmpty ? "code=\(json["code"].intValue)" : msg)")
        }
        let d = json["data"]
        let pages = (d["pages"].array ?? []).map { p in
            BiliPage(page: p["page"].intValue, cid: p["cid"].intValue,
                     part: p["part"].stringValue, duration: p["duration"].intValue)
        }
        return BiliVideoInfo(bvid: bvid, title: d["title"].stringValue, owner: d["owner"]["name"].stringValue,
                             pages: pages, duration: d["duration"].intValue, desc: d["desc"].stringValue,
                             tid: d["tid"].intValue)
    }

    /// 某个分P的字幕列表（不登录时通常只有 UP 主上传的字幕）。
    static func subtitles(bvid: String, cid: Int) async throws -> [BiliSubtitle] {
        guard let url = HTTP.url("https://api.bilibili.com/x/player/v2", query: ["bvid": bvid, "cid": String(cid)]) else {
            throw HTTPError.badURL
        }
        let json = try await getJSON(url)
        guard json["code"].int == 0 else {
            throw ProviderError.badResponse("获取字幕信息失败(\(json["code"].intValue))")
        }
        return (json["data"]["subtitle"]["subtitles"].array ?? []).map { s in
            var u = s["subtitle_url"].stringValue
            if u.hasPrefix("//") { u = "https:" + u }
            return BiliSubtitle(lan: s["lan"].stringValue, lanDoc: s["lan_doc"].stringValue, url: u)
        }.filter { !$0.url.isEmpty }
    }

    /// 取纯音频流地址（DASH 的 audio 轨），用于本地语音识别。
    /// 取纯音频流的候选下载地址（按优先级排序；主地址失败可依次试备用地址）。
    static func audioStreamCandidates(bvid: String, cid: Int) async throws -> [URL] {
        guard let url = HTTP.url("https://api.bilibili.com/x/player/playurl", query: [
            "bvid": bvid, "cid": String(cid), "fnval": "16", "fnver": "0", "fourk": "0", "qn": "64",
            "platform": "pc", "high_quality": "1",
        ]) else { throw HTTPError.badURL }
        let json = try await getJSON(url)
        guard json["code"].int == 0 else {
            throw ProviderError.badResponse("获取音频地址失败(\(json["code"].intValue))")
        }
        let data = json["data"]
        let audios = (data["dash"]["audio"].array ?? []).sorted { $0["bandwidth"].doubleValue < $1["bandwidth"].doubleValue }
        // 选码率最低但不低于 60k 的一档（体积小，识别足够）
        let pick = audios.first { $0["bandwidth"].doubleValue >= 60000 } ?? audios.first
        var raw: [String] = []
        if let pick {
            raw += strings(pick["baseUrl"]) + strings(pick["base_url"])
            raw += strings(pick["backupUrl"]) + strings(pick["backup_url"])
        }
        for d in data["durl"].array ?? [] { raw += strings(d["url"]) + strings(d["backup_url"]) }
        var seen: Set<String> = []
        return raw.compactMap { URL(string: $0) }.filter { $0.scheme == "https" && seen.insert($0.absoluteString).inserted }
    }

    /// 某个视频当前能下载的音频地址（逐个候选试探，返回第一个可用的）。
    static func audioStreamURL(bvid: String, cid: Int) async throws -> URL {
        let candidates = try await audioStreamCandidates(bvid: bvid, cid: cid)
        guard !candidates.isEmpty else { throw ASRError.failed("没有可用的音频流") }
        return candidates[0]
    }

    private static func strings(_ json: JSON) -> [String] {
        if let s = json.string { return [s] }
        return json.array?.compactMap { $0.string } ?? []
    }

    /// 下载字幕内容，返回 body 数组（每项 from/to/content）。
    static func subtitleBody(_ subtitle: BiliSubtitle) async throws -> [JSON] {
        guard let url = URL(string: subtitle.url) else { throw HTTPError.badURL }
        let json = try await HTTP.shared.json(url)
        return json["body"].array ?? []
    }
}

/// 从播放页地址里解析 BV 号和分P。
enum BiliURL {
    private static let bvidRegex = try! NSRegularExpression(pattern: "BV[0-9A-Za-z]{10}")

    static func parse(_ url: String) -> (bvid: String?, page: Int?) {
        guard let u = URL(string: url), let host = u.host else { return (nil, nil) }
        guard host.hasSuffix("bilibili.com") else { return (nil, nil) }
        let ns = url as NSString
        var bvid: String? = nil
        if let m = bvidRegex.firstMatch(in: url, range: NSRange(location: 0, length: ns.length)) {
            bvid = ns.substring(with: m.range)
        }
        var page: Int? = nil
        if let comps = URLComponents(string: url) {
            for item in comps.queryItems ?? [] where item.name == "p" {
                page = Int(item.value ?? "")
            }
        }
        return (bvid, page)
    }
}
