import Foundation
import Network
import WebKit

/// 进程内的 HTTP CONNECT 中转，用于「直连 B 站（不使用系统代理）」。
///
/// 开着代理软件（Clash 等）时，B 站的请求会从代理的出口发出，经常被风控（网页显示"出错啦"）。
/// WKWebView 只能指定"用什么代理"，没有"不走代理"的选项；macOS 15 上 Network.framework 和 URLSession
/// 的默认连接也都会自动走系统代理。所以这里用最底层的套接字：让网页把这个中转当成代理，
/// 中转再用普通套接字直接连目标网站（不受系统代理影响）。
/// 只监听本机 127.0.0.1，只有本机的程序能连它。
final class DirectRelay {
    static let shared = DirectRelay()

    /// 监听部分（套接字、端口）只在这个队列上读写
    private let queue = DispatchQueue(label: "cn.yhqiu.bililyrics.direct-relay")
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private(set) var port: UInt16 = 0
    private let counterLock = NSLock()
    private var openedCount = 0
    /// 启动以来接通过多少条连接（写进测试报告）
    var tunnelsOpened: Int { counterLock.lock(); defer { counterLock.unlock() }; return openedCount }

    /// 启动中转并返回它的端口；启动不了返回 nil。
    func start() -> UInt16? {
        var result: UInt16?
        queue.sync {
            if listenFD >= 0 { result = port; return }
            guard let (fd, p) = Self.listen() else { return }
            listenFD = fd
            port = p
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptPending() }
            source.setCancelHandler { close(fd) }
            source.resume()
            acceptSource = source
            result = p
        }
        return result
    }

    func stop() {
        queue.async {
            // 取消后在 cancel handler 里关闭套接字
            self.acceptSource?.cancel()
            self.acceptSource = nil
            self.listenFD = -1
            self.port = 0
        }
    }

    // MARK: - 监听

    /// 在 127.0.0.1 的随机端口上监听
    private static func listen() -> (fd: Int32, port: UInt16)? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 128) == 0 else { close(fd); return nil }
        var name = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &name) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        // 用 DispatchSource 等连接，套接字要设成非阻塞
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        return (fd, UInt16(bigEndian: name.sin_port))
    }

    private func acceptPending() {
        while listenFD >= 0 {
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else { return }
            // macOS 上 accept 出来的套接字会继承监听套接字的非阻塞标志，这里改回阻塞
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            var one: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(client, SOL_SOCKET, SO_KEEPALIVE, &one, socklen_t(MemoryLayout<Int32>.size))
            Thread.detachNewThread { self.serve(client) }
        }
    }

    // MARK: - 每个连接的处理（各自在一个线程上）

    private enum Head {
        case incomplete, malformed
        /// isConnect：CONNECT 隧道（发 200 应答后接通）；否则是普通 http 请求（请求行里带完整网址）。
        /// rest：连上目标网站后要立刻转过去的数据（隧道里是请求头之后的数据；普通 http 请求是整个请求）
        case tunnel(isConnect: Bool, target: String, rest: Data)
    }

    private func serve(_ client: Int32) {
        var buffered = Data()
        var head: Head = .incomplete
        while case .incomplete = head {
            var chunk = [UInt8](repeating: 0, count: 16384)
            let n = recv(client, &chunk, chunk.count, 0)
            guard n > 0 else { close(client); return }
            buffered.append(contentsOf: chunk[0..<n])
            head = Self.parseHead(buffered)
            if case .incomplete = head, buffered.count > 65536 { head = .malformed }
        }
        switch head {
        case let .tunnel(isConnect, target, rest):
            guard let (host, p) = Self.splitTarget(target), let upstream = Self.connectDirect(host: host, port: p) else {
                AppLog.note("直连中转：连不上 \(target)")
                Self.write(client, Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
                close(client)
                return
            }
            var greeting = Data()
            if isConnect { greeting = Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8) }
            if Self.write(client, greeting), Self.write(upstream, rest) {
                counterLock.lock()
                openedCount += 1
                let n = openedCount
                counterLock.unlock()
                if n == 1 || n % 50 == 0 { AppLog.note("直连中转：已接通 \(n) 条连接") }
                Self.pipe(client, upstream) // 返回时两个套接字都已经关闭
            } else {
                close(client)
                close(upstream)
            }
        case .malformed:
            Self.write(client, Data("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            close(client)
        case .incomplete:
            close(client)
        }
    }

    private static func parseHead(_ buffer: Data) -> Head {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return .incomplete }
        let text = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
        let rest = Data(buffer[end.upperBound...])
        let words = text.split(separator: " ", maxSplits: 2).map(String.init)
        guard words.count >= 2 else { return .malformed }
        if words[0].uppercased() == "CONNECT" { return .tunnel(isConnect: true, target: words[1], rest: rest) }
        // 普通 http 请求的请求行里是完整网址（代理格式）；按标准服务器也要接受这种写法，原样转过去即可
        guard let url = URL(string: words[1]), url.scheme?.lowercased() == "http", let host = url.host, !host.isEmpty else {
            return .malformed
        }
        return .tunnel(isConnect: false, target: "\(host):\(url.port ?? 80)", rest: buffer)
    }

    /// "host:port" 或 "[IPv6 地址]:port" → (主机, 端口)；没写端口按 443
    private static func splitTarget(_ target: String) -> (host: String, port: UInt16)? {
        guard let comps = URLComponents(string: "http://\(target)"), let host = comps.host, !host.isEmpty else { return nil }
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        return (bare, UInt16(comps.port ?? 443))
    }

    /// 直接连目标网站（普通套接字，不经过系统代理）。逐个候选地址试，直到连上。
    private static func connectDirect(host: String, port: UInt16) -> Int32? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var info: UnsafeMutablePointer<addrinfo>? = nil
        guard getaddrinfo(host, nil, &hints, &info) == 0 else { return nil }
        defer { freeaddrinfo(info) }
        var cur = info
        while let ai = cur?.pointee {
            cur = ai.ai_next
            let fd = socket(ai.ai_family, ai.ai_socktype, ai.ai_protocol)
            guard fd >= 0, let address = ai.ai_addr else { continue }
            // getaddrinfo 只解析主机名，端口要自己填上
            switch ai.ai_family {
            case AF_INET:
                address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_port = port.bigEndian }
            case AF_INET6:
                address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_port = port.bigEndian }
            default:
                close(fd)
                continue
            }
            // 非阻塞连接：连不上（或要等太久）就换下一个地址
            let flags = fcntl(fd, F_GETFL)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            if connect(fd, address, ai.ai_addrlen) == 0 || waitForConnect(fd) {
                _ = fcntl(fd, F_SETFL, flags)
                var one: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
                return fd
            }
            close(fd)
        }
        return nil
    }

    /// 非阻塞的 connect 返回"进行中"时，等它连上（最多 4 秒）
    private static func waitForConnect(_ fd: Int32) -> Bool {
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, 4000) > 0 else { return false }
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size)
        return error == 0
    }

    @discardableResult
    private static func write(_ fd: Int32, _ data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        let bytes = [UInt8](data)
        var offset = 0
        while offset < bytes.count {
            let n = bytes.withUnsafeBufferPointer { send(fd, $0.baseAddress! + offset, bytes.count - offset, 0) }
            if n > 0 { offset += n }
            else if n < 0 && errno == EINTR { continue }
            else { return false }
        }
        return true
    }

    /// 两个套接字互通：两个方向各占一个线程，读多少写多少。
    private static func pipe(_ a: Int32, _ b: Int32) {
        let group = DispatchGroup()
        for (from, to) in [(a, b), (b, a)] {
            group.enter()
            Thread.detachNewThread {
                copyAll(from: from, to: to)
                group.leave()
            }
        }
        group.wait()
        close(a)
        close(b)
    }

    /// 把 from 收到的数据全部转给 to。from 那边"发完了"就关闭 to 的发送端（对方能正常读到结束），
    /// 反方向的数据照常继续传；出错则把两个都关掉（另一方向的 recv 也会因此立刻返回）。
    private static func copyAll(from: Int32, to: Int32) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = recv(from, &buffer, buffer.count, 0)
            if n > 0 {
                var offset = 0
                var failed = false
                while offset < n {
                    let sent = buffer.withUnsafeBufferPointer { send(to, $0.baseAddress! + offset, n - offset, 0) }
                    if sent > 0 { offset += sent }
                    else if sent < 0 && errno == EINTR { continue }
                    else { failed = true; break }
                }
                if failed { break }
            } else if n == 0 {
                shutdown(to, SHUT_WR)
                return
            } else if errno != EINTR {
                break
            }
        }
        shutdown(from, SHUT_RDWR)
        shutdown(to, SHUT_RDWR)
    }
}

/// 「直连」开关对网页的部分：让网页改走进程内的中转（见 DirectRelay）。
enum DirectConnection {
    /// 对使用这个数据存储的网页生效，macOS 14 起才有这个接口。
    /// 注意：网页组件一旦被指定了代理，运行中就改不回"使用系统代理"（设成空也不行），所以只在打开直连时调用；
    /// 取消直连要重启软件。
    static func enable(on store: WKWebsiteDataStore) {
        guard #available(macOS 14.0, *) else { return }
        if let port = DirectRelay.shared.start(), let nwPort = NWEndpoint.Port(rawValue: port) {
            store.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: nwPort))]
        }
    }
}
