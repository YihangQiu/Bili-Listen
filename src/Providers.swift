import Foundation

struct LyricCandidate: Codable, Equatable, Identifiable {
    var provider: String
    var id: String
    var title: String
    var artist: String
    var album: String
    var duration: Double
}

struct SearchQuery: Equatable {
    var keyword: String
    var title: String?
    var artist: String?
}

protocol LyricsProvider {
    var name: String { get }
    func search(_ query: SearchQuery, limit: Int) async throws -> [LyricCandidate]
    func lyrics(for candidate: LyricCandidate) async throws -> Lyric
}

enum ProviderError: LocalizedError {
    case badResponse(String)
    case notFound

    var errorDescription: String? {
        switch self {
        case .badResponse(let message): return message
        case .notFound: return "没有找到结果"
        }
    }
}

// MARK: - 网易云音乐

struct NetEaseProvider: LyricsProvider {
    let name = "网易云"
    private let headers = ["Referer": "https://music.163.com/", "Origin": "https://music.163.com"]

    func search(_ query: SearchQuery, limit: Int) async throws -> [LyricCandidate] {
        guard let url = HTTP.url("https://music.163.com/api/search/get/web", query: [
            "s": query.keyword, "type": "1", "limit": String(limit), "offset": "0",
        ]) else { throw HTTPError.badURL }
        let json = try await HTTP.shared.json(url, headers: headers)
        guard json["code"].int == 200 else {
            throw ProviderError.badResponse("网易云搜索失败(code=\(json["code"].intValue))")
        }
        return (json["result"]["songs"].array ?? []).map { s in
            let artists = (s["artists"].array ?? []).map { $0["name"].stringValue }.filter { !$0.isEmpty }
            return LyricCandidate(provider: name, id: String(s["id"].intValue), title: s["name"].stringValue,
                                  artist: artists.joined(separator: "/"), album: s["album"]["name"].stringValue,
                                  duration: s["duration"].doubleValue / 1000)
        }.filter { $0.id != "0" }
    }

    func lyrics(for candidate: LyricCandidate) async throws -> Lyric {
        guard let url = HTTP.url("https://music.163.com/api/song/lyric", query: [
            "id": candidate.id, "lv": "1", "kv": "1", "tv": "-1",
        ]) else { throw HTTPError.badURL }
        let json = try await HTTP.shared.json(url, headers: headers)
        guard json["code"].int == 200 else {
            throw ProviderError.badResponse("网易云歌词获取失败(code=\(json["code"].intValue))")
        }
        let lrc = json["lrc"]["lyric"].stringValue
        let trans = json["tlyric"]["lyric"].string
        let instrumental = json["nolyric"].bool == true || json["uncollected"].bool == true
        return LRCParser.parse(lrc, translation: trans, source: name, title: candidate.title,
                               artist: candidate.artist, instrumental: instrumental)
    }
}

// MARK: - QQ 音乐

struct QQMusicProvider: LyricsProvider {
    let name = "QQ音乐"
    private let headers = ["Referer": "https://y.qq.com/"]

    func search(_ query: SearchQuery, limit: Int) async throws -> [LyricCandidate] {
        guard let url = HTTP.url("https://c.y.qq.com/soso/fcgi-bin/client_search_cp", query: [
            "cr": "1", "t": "0", "flag_qc": "0", "p": "1", "n": String(limit), "w": query.keyword, "format": "json",
        ]) else { throw HTTPError.badURL }
        let json = try await HTTP.shared.json(url, headers: headers)
        guard json["code"].int == 0 else {
            throw ProviderError.badResponse("QQ音乐搜索失败(code=\(json["code"].intValue))")
        }
        return (json["data"]["song"]["list"].array ?? []).map { s in
            let artists = (s["singer"].array ?? []).map { $0["name"].stringValue }.filter { !$0.isEmpty }
            return LyricCandidate(provider: name, id: s["songmid"].stringValue, title: s["songname"].stringValue,
                                  artist: artists.joined(separator: "/"), album: s["albumname"].stringValue,
                                  duration: s["interval"].doubleValue)
        }.filter { !$0.id.isEmpty }
    }

    func lyrics(for candidate: LyricCandidate) async throws -> Lyric {
        guard let url = HTTP.url("https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg", query: [
            "songmid": candidate.id, "format": "json", "nobase64": "1", "g_tk": "5381",
            "inCharset": "utf8", "outCharset": "utf-8",
        ]) else { throw HTTPError.badURL }
        let json = try await HTTP.shared.json(url, headers: headers)
        guard json["code"].int == 0 else {
            throw ProviderError.badResponse("QQ音乐歌词获取失败(code=\(json["code"].intValue))")
        }
        let lrc = json["lyric"].stringValue
        let trans = json["trans"].string
        return LRCParser.parse(lrc, translation: trans, source: name, title: candidate.title, artist: candidate.artist)
    }
}

// MARK: - LRCLIB（开源歌词库，对欧美/日语歌曲覆盖较好）

struct LRCLIBProvider: LyricsProvider {
    let name = "LRCLIB"

    func search(_ query: SearchQuery, limit: Int) async throws -> [LyricCandidate] {
        var items: [String] = []
        if let t = query.title, !t.isEmpty { items.append("track_name=\(enc(t))") }
        if let a = query.artist, !a.isEmpty { items.append("artist_name=\(enc(a))") }
        if items.isEmpty { items = ["q=\(enc(query.keyword))"] }
        let urlString = "https://lrclib.net/api/search?" + items.joined(separator: "&")
        guard let url = URL(string: urlString) else { throw HTTPError.badURL }
        let json = try await HTTP.shared.json(url)
        guard let arr = json.array else { return [] }
        return Array(arr.prefix(limit)).map { s in
            LyricCandidate(provider: name, id: String(s["id"].intValue), title: s["trackName"].stringValue,
                           artist: s["artistName"].stringValue, album: s["albumName"].stringValue,
                           duration: s["duration"].doubleValue)
        }
    }

    func lyrics(for candidate: LyricCandidate) async throws -> Lyric {
        guard let url = URL(string: "https://lrclib.net/api/get/\(candidate.id)") else { throw HTTPError.badURL }
        let json = try await HTTP.shared.json(url)
        guard !json.isNull else { throw ProviderError.notFound }
        let synced = json["syncedLyrics"].string
        let plain = json["plainLyrics"].string ?? ""
        let instrumental = json["instrumental"].bool == true
        let text = synced ?? plain
        return LRCParser.parse(text, translation: nil, source: name, title: candidate.title,
                               artist: candidate.artist, instrumental: instrumental)
    }

    private func enc(_ s: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#/:;,@$!'()*")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}
