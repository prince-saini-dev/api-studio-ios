import Foundation

/// A request or response body, as the protocol stores it.
struct CapturedBody: Equatable {
    var body: JSONValue?
    var sizeBytes: Int?
    var truncated: Bool

    static let none = CapturedBody(body: nil, sizeBytes: nil, truncated: false)
}

enum BodyCapture {
    private static let textualMarkers = ["json", "text", "xml", "javascript", "x-www-form-urlencoded", "graphql"]

    /// No content type: most APIs that omit it still send JSON or text.
    static func isTextual(_ contentType: String?) -> Bool {
        guard let contentType = contentType?.lowercased(), !contentType.isEmpty else { return true }
        return textualMarkers.contains { contentType.contains($0) }
    }

    /// - Parameters:
    ///   - data: the bytes kept (may be only the first part of the body).
    ///   - totalSize: the full body size when more was seen than `data` holds.
    static func capture(_ data: Data?, totalSize: Int? = nil, contentType: String?, maxBytes: Int) -> CapturedBody {
        guard let data = data else { return .none }
        let size = max(totalSize ?? 0, data.count)
        if size == 0 { return CapturedBody(body: nil, sizeBytes: 0, truncated: false) }
        // Binary bodies: null, with the size still filled in.
        guard isTextual(contentType) else { return CapturedBody(body: nil, sizeBytes: size, truncated: false) }
        if size > maxBytes || data.count > maxBytes {
            let text = String(decoding: data.prefix(maxBytes), as: UTF8.self)
            return CapturedBody(body: .string(text + "…"), sizeBytes: size, truncated: true)
        }
        let text = String(decoding: data, as: UTF8.self)
        let trimmed = text.drop { $0.isWhitespace }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("["), let json = JSONValue.parse(data) {
            return CapturedBody(body: json, sizeBytes: size, truncated: false)
        }
        return CapturedBody(body: .string(text), sizeBytes: size, truncated: false)
    }
}
