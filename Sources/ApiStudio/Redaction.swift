import Foundation

/// On-device redaction, with the same defaults as the Flutter and JS SDKs.
public struct Redactor {
    public static let redacted = "***REDACTED***"

    public static let defaultHeaders = ["authorization", "cookie", "set-cookie", "x-api-key", "proxy-authorization"]

    public static let defaultKeys = [
        "password", "token", "access_token", "refresh_token", "secret",
        "api_key", "authorization", "card_number", "cvv",
    ]

    private let headers: Set<String>
    private let keys: Set<String>

    public init(headers: [String] = [], keys: [String] = [], includeDefaults: Bool = true) {
        self.headers = Set(((includeDefaults ? Redactor.defaultHeaders : []) + headers).map { $0.lowercased() })
        self.keys = Set(((includeDefaults ? Redactor.defaultKeys : []) + keys).map(Redactor.normalize))
    }

    /// Case-insensitive and ignores `_` / `-`, so `accessToken` matches `access_token`.
    static func normalize(_ key: String) -> String {
        key.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
    }

    public func isSecretKey(_ key: String) -> Bool {
        keys.contains(Redactor.normalize(key))
    }

    public func redactHeaders(_ input: [String: String]?) -> [String: String]? {
        guard let input = input else { return nil }
        var result: [String: String] = [:]
        for (name, value) in input {
            let lower = name.lowercased()
            result[name] = headers.contains(lower) || isSecretKey(lower) ? Redactor.redacted : value
        }
        return result
    }

    public func redactBody(_ value: JSONValue?) -> JSONValue? {
        guard let value = value else { return nil }
        return redact(value, depth: 0)
    }

    private func redact(_ value: JSONValue, depth: Int) -> JSONValue {
        if depth > 20 { return value }
        switch value {
        case .array(let items):
            return .array(items.map { redact($0, depth: depth + 1) })
        case .object(let fields):
            var result: [String: JSONValue] = [:]
            for (key, item) in fields {
                result[key] = isSecretKey(key) ? .string(Redactor.redacted) : redact(item, depth: depth + 1)
            }
            return .object(result)
        default:
            return value
        }
    }

    private static let jsonPair = try? NSRegularExpression(pattern: #""([^"\\]+)"\s*:\s*("(?:[^"\\]|\\.)*"?|[^,}\]\s]+)"#)

    /// Scrubs `"key": value` pairs with a secret key out of free text, e.g. an error message quoting JSON.
    public func redactText(_ text: String) -> String {
        guard text.contains("\""), let pattern = Redactor.jsonPair else { return text }
        let result = NSMutableString(string: text)
        // From the end, so earlier ranges stay right.
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: result.length)).reversed() {
            let key = (text as NSString).substring(with: match.range(at: 1))
            if isSecretKey(key) { result.replaceCharacters(in: match.range, with: "\"\(key)\":\"\(Redactor.redacted)\"") }
        }
        return result as String
    }

    public func redactQuery(_ query: [String: JSONValue]?) -> [String: JSONValue]? {
        guard let query = query else { return nil }
        var result: [String: JSONValue] = [:]
        for (key, value) in query {
            result[key] = isSecretKey(key) ? .string(Redactor.redacted) : value
        }
        return result
    }

    /// Redacts secret query parameters inside a URL string, leaving everything else as it was.
    public func redactURL(_ url: String) -> String {
        guard let queryStart = url.firstIndex(of: "?") else { return url }
        let afterQuestion = url.index(after: queryStart)
        let hashStart = url[afterQuestion...].firstIndex(of: "#")
        let query = url[afterQuestion..<(hashStart ?? url.endIndex)]
        let redacted = query.split(separator: "&", omittingEmptySubsequences: false).map { pair -> String in
            guard let eq = pair.firstIndex(of: "=") else { return String(pair) }
            let key = Redactor.decode(String(pair[..<eq]))
            return isSecretKey(key) ? "\(pair[..<eq])=\(Redactor.redacted)" : String(pair)
        }.joined(separator: "&")
        return String(url[...queryStart]) + redacted + (hashStart.map { String(url[$0...]) } ?? "")
    }

    static func decode(_ value: String) -> String {
        let spaced = value.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }

    /// Parses the query string; repeated keys become arrays.
    static func parseQuery(_ url: String) -> [String: JSONValue]? {
        guard let queryStart = url.firstIndex(of: "?") else { return nil }
        let afterQuestion = url.index(after: queryStart)
        let hashStart = url[afterQuestion...].firstIndex(of: "#")
        let query = url[afterQuestion..<(hashStart ?? url.endIndex)]
        var result: [String: JSONValue] = [:]
        for pair in query.split(separator: "&") where !pair.isEmpty {
            let eq = pair.firstIndex(of: "=")
            let key = decode(String(eq.map { pair[..<$0] } ?? pair))
            let value = eq.map { decode(String(pair[pair.index(after: $0)...])) } ?? ""
            switch result[key] {
            case nil: result[key] = .string(value)
            case .array(let existing)?: result[key] = .array(existing + [.string(value)])
            case let existing?: result[key] = .array([existing, .string(value)])
            }
        }
        return result.isEmpty ? nil : result
    }
}
