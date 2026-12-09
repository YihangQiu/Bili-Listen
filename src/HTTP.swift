import Foundation

enum HTTPError: LocalizedError {
    case badURL
    case http(Int)
    case empty

    var errorDescription: String? {
        switch self {
        case .badURL: return "无效的网址"
        case .http(let code): return "服务器返回 HTTP \(code)"
        case .empty: return "服务器没有返回内容"
        }
    }
}

extension URLSessionConfiguration {
    /// 按「直连」设置决定要不要绕过系统代理（开着代理软件时，B 站的网页和接口经常被拦截）。
    func applyDirectConnection() {
        if AppSettings.shared.directConnection { connectionProxyDictionary = [:] }
    }
}

/// 共享的网络会话，带统一的 UA 与超时设置。
final class HTTP {
    private static let lock = NSLock()
    private static var current = HTTP()

    /// 当前的共享会话（「直连」设置变化后会整体换一个，所以每次都现取）
    static var shared: HTTP { lock.lock(); defer { lock.unlock() }; return current }

    /// 「直连」设置变化后调用：代理配置只在新建会话时生效，所以换一个新会话
    static func reloadSession() {
        lock.lock(); current = HTTP(); lock.unlock()
    }

    static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.6 Safari/605.1.15"

    let session: URLSession

    /// 这个会话是不是绕过了系统代理（测试报告用）
    var isDirect: Bool { session.configuration.connectionProxyDictionary?.isEmpty == true }

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.applyDirectConnection()
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 30
        cfg.httpAdditionalHeaders = [
            "User-Agent": HTTP.userAgent,
            "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
        ]
        session = URLSession(configuration: cfg)
    }

    static func url(_ base: String, query: [String: String]) -> URL? {
        var comps = URLComponents(string: base)
        comps?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        return comps?.url
    }

    func data(_ url: URL, headers: [String: String] = [:]) async throws -> Data {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw HTTPError.empty }
        guard (200..<300).contains(http.statusCode) else { throw HTTPError.http(http.statusCode) }
        return data
    }

    func string(_ url: URL, headers: [String: String] = [:]) async throws -> String {
        let data = try await self.data(url, headers: headers)
        if let s = String(data: data, encoding: .utf8) { return s }
        let gbk = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        return String(data: data, encoding: gbk) ?? ""
    }

    func json(_ url: URL, headers: [String: String] = [:]) async throws -> JSON {
        let data = try await self.data(url, headers: headers)
        return try JSON(data: data)
    }
}
