import Foundation

/// Settings for the activity trail: an on-device record of screens, taps, API calls, app
/// pauses, internet outages and crashes, kept across launches. Problem reports are built from
/// it. Nothing in it leaves the device until the user shares a report.
public struct ActivityTrailOptions {
    /// Entries kept, across launches; the oldest go first.
    public var maxEntries = 2000
    /// Entries older than this are left out and deleted. Default 7 days.
    public var maxAge: TimeInterval = 7 * 24 * 60 * 60
    /// Records your view controllers as screens when they appear. Use `ApiStudio.trackScreen` for SwiftUI.
    public var trackViewControllers = true
    /// Records taps on UIKit controls, cells and views with a tap gesture. Use `ApiStudio.trackTap` for SwiftUI.
    public var trackTaps = true
    /// Uses a tapped control's visible text as its label. Turn it off if your lists show personal
    /// data; taps are then labelled by accessibility identifier and type only. Typed text is never recorded.
    public var recordTapText = true
    /// Notes when the internet was missing. When an API call gets no response, and while offline
    /// with the app open, this opens a connection to your API's host, `cloudflare.com` and
    /// `8.8.8.8` without sending data.
    public var trackConnectivity = true
    /// Your app's own details for every report (last sync, pending orders, …), redacted like
    /// request bodies. Called on a background queue; gets 3 seconds.
    public var reportContext: (() -> [String: JSONValue])?

    public init() {}
}

struct TrailEntry: Codable, Equatable {
    var timestamp: String
    var sessionId: String
    /// `navigation`, `tap`, `http`, `app`, `network`, `crash`, or the app's own breadcrumb category.
    var category: String
    var message: String
    var level: String?
    var screen: String?
    var data: [String: JSONValue]?
    var noInternet: Bool?

    enum CodingKeys: String, CodingKey {
        case timestamp, category, message, level, screen, data
        case sessionId = "session_id"
        case noInternet = "no_internet"
    }
}

/// The stored trail. Safe to call from any thread; files are only touched on the work queue.
final class ActivityTrail {
    /// API calls kept for a report. A report never holds more.
    static let maxApiCalls = 50
    static let maxBodyChars = 8_000
    static let maxStackChars = 20_000

    let options: ActivityTrailOptions
    private let sessionId: String
    private let redactor: Redactor
    private let workQueue: DispatchQueue
    private let entries: JSONLines<TrailEntry>
    private let calls: JSONLines<ApiLog>
    private let lock = NSLock()
    private var screenName: String?
    private var inForeground = false

    init(options: ActivityTrailOptions, sessionId: String, redactor: Redactor, directory: URL?, workQueue: DispatchQueue) {
        self.options = options
        self.sessionId = sessionId
        self.redactor = redactor
        self.workQueue = workQueue
        entries = JSONLines(fileURL: directory?.appendingPathComponent("trail.jsonl"), max: max(1, options.maxEntries))
        calls = JSONLines(fileURL: directory?.appendingPathComponent("trail-calls.jsonl"), max: ActivityTrail.maxApiCalls)
    }

    var currentScreen: String? {
        lock.lock()
        defer { lock.unlock() }
        return screenName
    }

    func record(_ category: String, _ message: String, level: String? = nil, data: [String: JSONValue]? = nil, timestamp: String? = nil) {
        let valid = timestamp.flatMap { ISO8601.date(from: $0) != nil ? $0 : nil }
        add(TrailEntry(timestamp: valid ?? ISO8601.now(), sessionId: sessionId, category: category, message: message, level: level,
                       screen: category == "navigation" ? nil : currentScreen, data: data))
    }

    private func add(_ entry: TrailEntry) {
        var entry = entry
        entry.message = redactor.redactText(entry.message).cut(ApiStudioClient.maxBreadcrumbMessage)
        if let data = entry.data, case .object(let fields)? = redactor.redactBody(.object(data)) {
            entry.data = fields.mapValues { value in value.stringValue.map { .string(redactor.redactText($0)) } ?? value }
        }
        workQueue.async { self.entries.append(entry) }
    }

    /// Anything after `?` is dropped: a route can carry personal data.
    func screen(_ name: String, timestamp: String? = nil) {
        let to = name.beforeQuery
        lock.lock()
        let from = screenName
        let changed = !to.isEmpty && to != from
        if changed { screenName = to }
        lock.unlock()
        guard changed else { return }
        record("navigation", from.map { "\($0) → \(to)" } ?? to,
               data: ["from": from.map(JSONValue.string) ?? .null, "to": .string(to)], timestamp: timestamp)
    }

    /// `App paused` / `App resumed`, once per change.
    func setForeground(_ foreground: Bool) {
        lock.lock()
        let changed = inForeground != foreground
        inForeground = foreground
        lock.unlock()
        if changed { record("app", foreground ? "App resumed" : "App paused") }
    }

    /// `log` is the finished, redacted API log.
    func apiCall(_ log: ApiLog) {
        let path = log.url.beforeQuery
        var data: [String: JSONValue] = [
            "method": .string(log.method), "url": .string(path),
            "status_code": .int(Int64(log.statusCode)), "duration_ms": .int(Int64(log.durationMs)),
        ]
        if let error = log.error { data["error"] = .string(String(error.prefix(200))) }
        record("http", "\(log.method) \(path) \(log.statusCode == 0 ? "failed" : String(log.statusCode))",
               level: log.status == "success" ? "info" : log.status == "cancelled" ? "warning" : "error", data: data, timestamp: log.timestamp)
        workQueue.async {
            var stored = log
            stored.device = nil // the same for every call; the report states it once
            stored.app = nil
            stored.user = nil
            stored.sdk = nil
            stored.request?.body = ActivityTrail.cut(log.request?.body)
            stored.response?.body = ActivityTrail.cut(log.response?.body)
            self.calls.append(stored)
        }
    }

    private static func cut(_ body: JSONValue?) -> JSONValue? {
        guard let body = body else { return nil }
        let text = body.text
        guard text.count > maxBodyChars else { return body }
        return .string("\(text.prefix(maxBodyChars))…[cut for the report: \(text.count) characters in all]")
    }

    /// `event` may be a crash of the last launch, which it then belongs to.
    func crash(_ event: ErrorEvent) {
        let isCurrent = event.sessionId == nil || event.sessionId == sessionId
        let lastScreen = event.breadcrumbs?.last { $0.category == "navigation" }
            .flatMap { $0.data?["to"]?.stringValue ?? $0.message?.navigationTarget }?.beforeQuery
        var data: [String: JSONValue] = [
            "exception_type": .string(event.exceptionType), "fatal": .bool(event.fatal), "handled": .bool(event.handled),
        ]
        if let stack = event.stackTrace { data["stack_trace"] = .string(stack.cut(ActivityTrail.maxStackChars)) }
        if let tags = event.tags { data["tags"] = .object(tags.mapValues(JSONValue.string)) }
        if let extra = event.extra { data["extra"] = .object(extra) }
        add(TrailEntry(
            timestamp: event.timestamp, sessionId: event.sessionId ?? sessionId, category: "crash",
            message: event.message.map { "\(event.exceptionType): \($0)" } ?? event.exceptionType,
            level: event.fatal ? "fatal" : "error", screen: isCurrent ? currentScreen : lastScreen, data: data
        ))
    }

    // MARK: Work queue only

    func readEntries() -> [TrailEntry] { recent(entries.read()) { $0.timestamp } }
    func readCalls() -> [ApiLog] { recent(calls.read()) { $0.timestamp } }

    private func recent<T>(_ items: [T], _ timestamp: (T) -> String) -> [T] {
        let cutoff = Date().addingTimeInterval(-options.maxAge)
        return items.enumerated()
            .compactMap { item in ISO8601.date(from: timestamp(item.element)).map { (at: $0, index: item.offset, value: item.element) } }
            .filter { $0.at >= cutoff }
            .sorted { ($0.at, $0.index) < ($1.at, $1.index) }
            .map { $0.value }
    }

    func prune() {
        let cutoff = Date().addingTimeInterval(-options.maxAge)
        entries.retain { (ISO8601.date(from: $0.timestamp) ?? .distantPast) >= cutoff }
        calls.retain { (ISO8601.date(from: $0.timestamp) ?? .distantPast) >= cutoff }
    }

    func clear() {
        entries.clear()
        calls.clear()
    }
}

/// A list in a file, one JSON object per line, so adding one is a short append instead of a
/// rewrite. Without a file it stays in memory. Not thread-safe: used on the work queue only.
final class JSONLines<T: Codable> {
    private let fileURL: URL?
    private let max: Int
    private var memory: [T] = []
    private var stored: Int?

    init(fileURL: URL?, max: Int) {
        self.fileURL = fileURL
        self.max = max
    }

    func append(_ item: T) {
        guard let fileURL = fileURL else {
            memory = (memory + [item]).suffix(max)
            return
        }
        guard let line = try? JSONEncoder().encode(item) else { return }
        // The leading line break ends a line that a dying process left half-written.
        let data = Data([0x0A]) + line
        if stored == nil { stored = lines().count }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            handle.seekToEndOfFile()
            // Not FileHandle.write(_:), which raises an uncatchable exception when the disk is full.
            data.withUnsafeBytes { _ = Darwin.write(handle.fileDescriptor, $0.baseAddress, $0.count) }
            handle.closeFile()
        } else {
            try? data.write(to: fileURL, options: .atomic)
        }
        stored = (stored ?? 0) + 1
        if let count = stored, count > max + Swift.max(50, max / 10) { rewrite(lines().suffix(max)) }
    }

    /// Everything kept, in the order it was added. Unreadable lines are skipped.
    func read() -> [T] {
        guard fileURL != nil else { return memory }
        let decoder = JSONDecoder()
        return lines().suffix(max).compactMap { try? decoder.decode(T.self, from: $0) }
    }

    func retain(_ keep: (T) -> Bool) {
        let all = read()
        let kept = all.filter(keep)
        guard kept.count != all.count else { return }
        memory = fileURL == nil ? kept : []
        rewrite(kept.compactMap { try? JSONEncoder().encode($0) })
    }

    func clear() {
        memory = []
        stored = 0
        if let fileURL = fileURL { try? FileManager.default.removeItem(at: fileURL) }
    }

    private func lines() -> [Data] {
        guard let fileURL = fileURL, let data = try? Data(contentsOf: fileURL) else { return [] }
        return data.split(separator: 0x0A).map { Data($0) }
    }

    private func rewrite<S: Sequence>(_ lines: S) where S.Element == Data {
        guard let fileURL = fileURL else { return }
        var data = Data()
        var count = 0
        for line in lines {
            data.append(0x0A)
            data.append(line)
            count += 1
        }
        try? data.write(to: fileURL, options: .atomic)
        stored = count
    }
}

extension String {
    func cut(_ max: Int) -> String { count > max ? "\(prefix(max))…" : self }

    var beforeQuery: String { firstIndex(of: "?").map { String(self[..<$0]) } ?? self }

    /// `Cart → Pay` gives `Pay`.
    var navigationTarget: String {
        range(of: "→ ", options: .backwards).map { String(self[$0.upperBound...]) } ?? self
    }
}

extension JSONValue {
    /// A string as it is, anything else as JSON.
    var text: String {
        if case .string(let value) = self { return value }
        return json(pretty: false)
    }

    func json(pretty: Bool) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        // Wrapped, because iOS 13 cannot encode a bare number or string.
        guard let data = try? encoder.encode([self]), let text = String(data: data, encoding: .utf8) else { return "" }
        let inner = text.dropFirst().dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
        return pretty ? inner.replacingOccurrences(of: "\n  ", with: "\n") : inner
    }

    static func encoding<T: Encodable>(_ value: T) -> JSONValue? {
        (try? JSONEncoder().encode(value)).flatMap(JSONValue.parse)
    }
}

/// `2h 05m`, `3m 10s`, `12s`.
func formatDuration(_ interval: TimeInterval) -> String {
    let seconds = max(1, Int(interval))
    let (minutes, hours) = (seconds / 60, seconds / 3600)
    if hours > 0 { return String(format: "%dh %02dm", hours, minutes % 60) }
    if minutes > 0 { return String(format: "%dm %02ds", minutes, seconds % 60) }
    return "\(seconds)s"
}
