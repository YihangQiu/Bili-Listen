import Foundation

/// 运行日志（内存里留最近 200 条），自动化测试时写进报告，方便排查"为什么没出字幕"。
enum AppLog {
    private static let lock = NSLock()
    private static var lines: [String] = []
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static func note(_ text: String) {
        lock.lock()
        lines.append(formatter.string(from: Date()) + " " + text)
        if lines.count > 200 { lines.removeFirst(lines.count - 200) }
        lock.unlock()
    }

    static var recent: [String] {
        lock.lock(); defer { lock.unlock() }
        return lines
    }
}
