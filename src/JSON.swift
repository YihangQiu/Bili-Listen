import Foundation

/// 轻量的动态 JSON 包装，用来宽容地解析各家歌词接口返回的结构。
enum JSON {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSON])
    case object([String: JSON])

    init(_ any: Any?) {
        switch any {
        case nil:
            self = .null
        case let v as NSNumber:
            if CFGetTypeID(v) == CFBooleanGetTypeID() {
                self = .bool(v.boolValue)
            } else {
                self = .number(v.doubleValue)
            }
        case let v as String:
            self = .string(v)
        case let v as [Any?]:
            self = .array(v.map { JSON($0) })
        case let v as [Any]:
            self = .array(v.map { JSON($0) })
        case let v as [String: Any?]:
            self = .object(v.mapValues { JSON($0) })
        case let v as [String: Any]:
            self = .object(v.mapValues { JSON($0) })
        default:
            self = .null
        }
    }

    init(data: Data) throws {
        self.init(try JSONSerialization.jsonObject(with: data))
    }

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    subscript(key: String) -> JSON {
        if case .object(let dict) = self { return dict[key] ?? .null }
        return .null
    }

    subscript(index: Int) -> JSON {
        if case .array(let arr) = self, index >= 0, index < arr.count { return arr[index] }
        return .null
    }

    var string: String? {
        switch self {
        case .string(let s): return s
        case .number(let n):
            if n == n.rounded() && abs(n) < 1e15 { return String(Int(n)) }
            return String(n)
        case .bool(let b): return b ? "true" : "false"
        default: return nil
        }
    }

    var double: Double? {
        switch self {
        case .number(let n): return n
        case .string(let s): return Double(s)
        default: return nil
        }
    }

    var int: Int? {
        guard let d = double, d.isFinite else { return nil }
        return Int(d.rounded())
    }

    var bool: Bool? {
        switch self {
        case .bool(let b): return b
        case .number(let n): return n != 0
        case .string(let s): return s == "true" || s == "1"
        default: return nil
        }
    }

    var array: [JSON]? {
        if case .array(let a) = self { return a }
        return nil
    }

    var object: [String: JSON]? {
        if case .object(let o) = self { return o }
        return nil
    }

    var stringValue: String { string ?? "" }
    var doubleValue: Double { double ?? 0 }
    var intValue: Int { int ?? 0 }
}
