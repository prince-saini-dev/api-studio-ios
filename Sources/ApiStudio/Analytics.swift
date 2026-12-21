import Foundation

// App analytics for the portal's Analytics page: users, sessions, screens and events.
//
// The same rules apply in every API Studio SDK (Flutter, Android, iOS, JavaScript), so the portal
// counts them the same way:
// - on whenever an API key is set; `options.analytics = false` turns it off;
// - `session_start` on launch, and when the app comes back after 30 minutes or more in the background;
// - `screen_view` for every screen change (UIKit view controllers automatically, SwiftUI with
//   `ApiStudio.trackScreen`), ignoring a repeat of the screen already on top;
// - the app's own events from `ApiStudio.trackEvent`;
// - users are counted by the install id, a random id kept on the device;
// - events wait up to 30 s and go in batches of 50 to `/api/v1/analytics/events`, and everything is
//   sent when the app goes to the background.

enum AnalyticsLimits {
    static let batch = 50
    static let maxQueue = 1_000
    static let flushInterval: TimeInterval = 30
    static let sessionTimeout: TimeInterval = 30 * 60
    static let maxEventName = 100
    static let maxScreenName = 200
    static let maxParameters = 25
    static let maxParameterKey = 40
    static let maxParameterValue = 500
}

/// One analytics event as the backend stores it.
struct AnalyticsEvent: Codable, Equatable {
    var id: String
    var eventName: String
    var screenName: String?
    var anonymousUserId: String?
    var sessionId: String?
    var timestamp: String
    var parameters: [String: JSONValue]

    enum CodingKeys: String, CodingKey {
        case id
        case eventName = "event_name"
        case screenName = "screen_name"
        case anonymousUserId = "anonymous_user_id"
        case sessionId = "session_id"
        case timestamp
        case parameters
    }
}

/// Keeps the first 25 keys (in key order); numbers, booleans and nil stay, strings are cut at 500
/// characters and anything else becomes its string form.
func cleanAnalyticsParameters(_ input: [String: Any?]?) -> [String: JSONValue] {
    var out: [String: JSONValue] = [:]
    guard let input = input else { return out }
    for rawKey in input.keys.sorted() {
        if out.count >= AnalyticsLimits.maxParameters { break }
        let key = String(rawKey.trimmingCharacters(in: .whitespacesAndNewlines).prefix(AnalyticsLimits.maxParameterKey))
        if key.isEmpty { continue }
        out[key] = analyticsValue(input[rawKey] ?? nil)
    }
    return out
}

private func analyticsValue(_ value: Any?) -> JSONValue {
    let limit = AnalyticsLimits.maxParameterValue
    switch value {
    case nil: return .null
    case let bool as Bool: return .bool(bool)
    case let int as Int: return .int(Int64(int))
    case let int as Int64: return .int(int)
    case let int as Int32: return .int(Int64(int))
    case let double as Double: return double.isFinite ? .double(double) : .null
    case let float as Float: return float.isFinite ? .double(Double(float)) : .null
    case let string as String: return .string(String(string.prefix(limit)))
    case let json as JSONValue: return json
    case let value?: return .string(String(String(describing: value).prefix(limit)))
    }
}

/// Session, current screen and event building. Thread-safe.
final class AnalyticsState {
    private let lock = NSLock()
    private let now: () -> Date
    private var _sessionId: String?
    private var _currentScreen: String?
    private var backgroundedAt: Date?

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    var sessionId: String? {
        lock.lock()
        defer { lock.unlock() }
        return _sessionId
    }

    var currentScreen: String? {
        lock.lock()
        defer { lock.unlock() }
        return _currentScreen
    }

    @discardableResult
    func newSession() -> String {
        lock.lock()
        defer { lock.unlock() }
        let id = UUID().uuidString.lowercased()
        _sessionId = id
        return id
    }

    func onBackground() {
        lock.lock()
        defer { lock.unlock() }
        if backgroundedAt == nil { backgroundedAt = now() }
    }

    /// True when a new session should start: back after 30 minutes or more.
    func onForeground() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let since = backgroundedAt else { return false }
        backgroundedAt = nil
        return now().timeIntervalSince(since) >= AnalyticsLimits.sessionTimeout
    }

    /// The screen to record, or nil for an empty name or a repeat of the screen on top.
    func enterScreen(_ name: String) -> String? {
        let clean = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(AnalyticsLimits.maxScreenName))
        lock.lock()
        defer { lock.unlock() }
        if clean.isEmpty || clean == _currentScreen { return nil }
        _currentScreen = clean
        return clean
    }

    func event(_ name: String, anonymousId: String?, parameters: [String: Any?]?) -> AnalyticsEvent? {
        let clean = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(AnalyticsLimits.maxEventName))
        if clean.isEmpty { return nil }
        lock.lock()
        let (session, screen) = (_sessionId, _currentScreen)
        lock.unlock()
        return AnalyticsEvent(id: UUID().uuidString.lowercased(), eventName: clean, screenName: screen,
                              anonymousUserId: anonymousId, sessionId: session,
                              timestamp: ISO8601.string(from: now()), parameters: cleanAnalyticsParameters(parameters))
    }
}
