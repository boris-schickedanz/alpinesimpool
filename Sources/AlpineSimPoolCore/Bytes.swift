import Foundation

public enum ByteSize {
    public static func gib(_ value: Double) -> Int64 {
        Int64(value * 1024 * 1024 * 1024)
    }

    public static func parse(_ raw: String) throws -> Int64 {
        let s = raw.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "_", with: "")
        guard !s.isEmpty else { throw PoolError.invalid("empty size") }
        var index = s.startIndex
        while index < s.endIndex {
            let ch = s[index]
            if ch.isNumber || ch == "." {
                index = s.index(after: index)
                continue
            }
            break
        }
        guard index != s.startIndex, let number = Double(s[..<index]) else {
            throw PoolError.invalid("size \(raw) has no number")
        }
        let unit = s[index...].uppercased()
        let multiplier: Double
        switch unit {
        case "", "B": multiplier = 1
        case "K", "KB", "KIB": multiplier = 1024
        case "M", "MB", "MIB": multiplier = 1024 * 1024
        case "G", "GB", "GIB": multiplier = 1024 * 1024 * 1024
        default: throw PoolError.invalid("unknown size unit \(unit)")
        }
        return try whole(number * multiplier)
    }

    /// Converting a number that does not fit would end the process.
    static func whole(_ value: Double) throws -> Int64 {
        guard value.magnitude < 9e18 else { throw PoolError.invalid("size is too large") }
        return Int64(value)
    }

    public static func format(_ n: Int64) -> String {
        if n < 0 { return "-" + format(-n) }
        let kb = 1024.0
        let mb = kb * 1024
        let gb = mb * 1024
        let f = Double(n)
        if f >= gb { return trim(f / gb) + " GB" }
        if f >= 10 * mb { return String(format: "%.0f MB", f / mb) }
        if f >= mb { return String(format: "%.1f MB", f / mb) }
        if f >= kb { return String(format: "%.0f KB", f / kb) }
        return "\(n) B"
    }

    public static func duration(_ ms: Double) -> String {
        if ms < 0 { return "-" + duration(-ms) }
        if ms < 10 { return String(format: "%.1f ms", ms) }
        if ms < 1000 { return String(format: "%.0f ms", ms) }
        return String(format: "%.1f s", ms / 1000)
    }

    private static func trim(_ value: Double) -> String {
        var s = String(format: "%.2f", value)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }
}

public struct ByteCount: Codable, Sendable, Equatable {
    public var raw: Int64

    public init(_ raw: Int64) { self.raw = raw }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Int64.self) {
            raw = value
            return
        }
        if let value = try? container.decode(Double.self) {
            raw = try ByteSize.whole(value)
            return
        }
        if let text = try? container.decode(String.self) {
            raw = try ByteSize.parse(text)
            return
        }
        throw PoolError.invalid("bad byte count")
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(raw)
    }
}
