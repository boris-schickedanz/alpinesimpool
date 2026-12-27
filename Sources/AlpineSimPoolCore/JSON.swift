import Foundation

public enum AlpineJSON {
    public static func pretty<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(value)
    }
}

enum JSON {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func data<T: Encodable>(_ value: T) throws -> Data {
        try encoder().encode(value)
    }

    static func object<T: Encodable>(_ value: T) throws -> Any {
        let encoded = try data(value)
        return try JSONSerialization.jsonObject(with: encoded)
    }

    static func pretty(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return String(describing: value)
        }
        return text
    }
}

func httpStatus(of error: Error) -> Int {
    if error is WidgetFailure { return 409 }
    if let pool = error as? PoolError { return pool.statusCode }
    let message = "\(error)".lowercased()
    if message.contains("required") || message.contains("invalid") || message.contains("not absolute") {
        return 400
    }
    return 500
}
