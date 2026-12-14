import CoreText
import Foundation

/// What goes into a problem report.
public struct ReportOptions {
    /// What the user said went wrong.
    public var note: String?
    /// Only this much time before now; nil for everything stored.
    public var since: TimeInterval?
    /// API calls to include with request and response, at most 50.
    public var maxApiLogs: Int
    /// Set false to leave request and response bodies out.
    public var includeBodies: Bool
    /// More of your app's details, on top of `ActivityTrailOptions.reportContext`.
    public var extra: [String: JSONValue]

    public init(note: String? = nil, since: TimeInterval? = nil, maxApiLogs: Int = 50, includeBodies: Bool = true,
                extra: [String: JSONValue] = [:]) {
        self.note = note
        self.since = since
        self.maxApiLogs = maxApiLogs
        self.includeBodies = includeBodies
        self.extra = extra
    }
}

/// A problem report, ready to send to your support or development team.
public struct SupportReport {
    /// The whole report as one PDF file.
    public let pdf: Data
    public let text: String
    /// Every detail, machine-readable.
    public let json: String
    /// The main problems, most important first.
    public let findings: [String]
    /// E.g. `api_studio_report_20261214_104201.pdf`.
    public let fileName: String
    public let apiCalls: Int
    public let failedApiCalls: Int
    public let crashes: Int
}

public enum SupportReportError: Error {
    /// Set `options.activityTrail` in `ApiStudio.start` to build problem reports.
    case activityTrailIsOff
}

struct ReportBlock {
    enum Kind { case title, heading, text, bullet, code }
    var kind: Kind
    var text: String
}

/// Builds a report from the trail. Mirrors the Flutter, JS and Android SDKs.
struct ReportBuilder {
    private struct Launch {
        var session: String, start: Date, end: Date
        var events: Int, crashes: Int, failedCalls: Int
        var lastScreen: String?
        var ended: String
    }

    private struct Screen {
        var name: String
        var visits = 0, taps = 0, calls = 0, failedCalls = 0, crashes = 0
        var time: TimeInterval = 0
    }

    private static let maxFindings = 5

    private var entries: [TrailEntry]
    private var calls: [ApiLog]
    /// `session_id`, `app`, `device`, `user`, `sdk`, `custom`.
    private let context: [String: JSONValue]
    private let options: ReportOptions
    private let now: Date
    private let from: Date?
    private let session: String
    private var outages: [(from: Date, to: Date)] = []
    private var launches: [Launch] = []
    private var screens: [Screen] = []

    private var crashes: [TrailEntry] { entries.filter { $0.category == "crash" } }

    /// `trail` and `calls` are oldest first.
    init(trail: [TrailEntry], calls: [ApiLog], context: [String: JSONValue], options: ReportOptions, now: Date) {
        let from = options.since.flatMap { $0 > 0 ? now.addingTimeInterval(-$0) : nil }
        let start = from ?? .distantPast
        self.from = from
        self.context = context
        self.options = options
        self.now = now
        session = context["session_id"]?.stringValue ?? ""
        entries = trail.filter { $0.at >= start }
        self.calls = calls.filter { $0.at >= start }.suffix(max(0, min(ActivityTrail.maxApiCalls, options.maxApiLogs))).reversed()
        if !options.includeBodies {
            for index in self.calls.indices {
                self.calls[index].request?.body = nil
                self.calls[index].response?.body = nil
            }
        }
        outages = offlinePeriods()
        for index in entries.indices where entries[index].isFailedCall {
            let data = entries[index].data ?? [:]
            if hadNoInternet(entries[index].at, status: data.integer("status_code"), durationMs: data.integer("duration_ms")) {
                entries[index].noInternet = true
            }
        }
        launches = findLaunches()
        screens = findScreens()
    }

    func build() -> SupportReport {
        let findings = findProblems()
        let trimmed = options.note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let note = trimmed.isEmpty ? nil : trimmed
        var about: [String: JSONValue] = ["format": "api_studio_support_report", "version": 2, "generated_at": .string(ISO8601.string(from: now))]
        if let note = note { about["note"] = .string(note) }
        if let from = from { about["since"] = .string(ISO8601.string(from: from)) }
        if let sdk = context["sdk"] { about["sdk"] = sdk }
        var json: [String: JSONValue] = [
            "report": .object(about),
            "findings": .array(findings.map(JSONValue.string)),
            "launches": .array(launches.map(ReportBuilder.json)),
            "screens": .array(screens.map(ReportBuilder.json)),
            "timeline": .array(entries.compactMap(JSONValue.encoding)),
            "crashes": .array(crashes.compactMap(JSONValue.encoding)),
            "api_logs": .array(calls.compactMap(JSONValue.encoding)),
        ]
        for key in ["app", "device", "user", "session_id", "custom"] { json[key] = context[key] }
        let blocks = layout(note: note, findings: findings)
        return SupportReport(
            pdf: ReportPDF.render(blocks), text: ReportBuilder.text(blocks), json: JSONValue.object(json).json(pretty: true),
            findings: findings, fileName: "api_studio_report_\(ReportBuilder.local(now, "yyyyMMdd_HHmmss")).pdf",
            apiCalls: calls.count, failedApiCalls: calls.filter { $0.status == "error" }.count, crashes: crashes.count
        )
    }

    // MARK: Analysis

    /// When the internet was missing. An outage still open when a launch ends stops with its last entry.
    private func offlinePeriods() -> [(from: Date, to: Date)] {
        var periods: [(from: Date, to: Date)] = []
        var start: Date?
        var last = now
        var launch: String?
        func close(_ end: Date) {
            if let begin = start { periods.append((begin, max(begin, end))) }
            start = nil
        }
        for entry in entries {
            if entry.sessionId != launch {
                close(last)
                launch = entry.sessionId
            }
            if entry.category == "network", case .bool(let online)? = entry.data?["online"] {
                if online { close(entry.at) } else if start == nil { start = entry.at }
            }
            last = entry.at
        }
        close(now)
        return periods
    }

    private func hadNoInternet(_ start: Date, status: Int, durationMs: Int) -> Bool {
        let end = start.addingTimeInterval(Double(durationMs) / 1000)
        return status == 0 && outages.contains { end >= $0.from && start <= $0.to }
    }

    private func findLaunches() -> [Launch] {
        var groups: [[TrailEntry]] = []
        for entry in entries {
            if groups.last?.first?.sessionId == entry.sessionId { groups[groups.count - 1].append(entry) } else { groups.append([entry]) }
        }
        return groups.map { group in
            // A network change can be noted just after the app was paused; it says nothing about the end.
            let last = group.last { $0.category != "network" } ?? group[group.count - 1]
            // API calls and notes can still arrive in the background, so only these say where the app was.
            let state = group.last { ["app", "navigation", "tap"].contains($0.category) }?.message
            let ended: String
            if group[0].sessionId == session { ended = "current" }
            else if last.category == "crash" { ended = "after_crash" }
            else if state == "App paused" { ended = "background" }
            else if state == nil || state == "App started" { ended = "unknown" }
            else { ended = "in_use" }
            return Launch(session: group[0].sessionId, start: group[0].at, end: last.at, events: group.count,
                          crashes: group.filter { $0.category == "crash" }.count, failedCalls: group.filter { $0.isFailedCall }.count,
                          lastScreen: group.last { $0.category == "navigation" }?.target, ended: ended)
        }
    }

    /// Time on a screen leaves out time in the background. Most visited first.
    private func findScreens() -> [Screen] {
        var stats: [String: Screen] = [:]
        var current: String?
        var enteredAt: Date?
        var last = Date.distantPast
        var launch: String?
        func leave(_ at: Date) {
            if let name = current, let start = enteredAt { stats[name]?.time += max(0, at.timeIntervalSince(start)) }
            enteredAt = nil
        }
        for entry in entries {
            if entry.sessionId != launch {
                leave(last)
                current = nil
                launch = entry.sessionId
            }
            switch entry.category {
            case "navigation":
                leave(entry.at)
                current = entry.target
                enteredAt = entry.at
                stats[entry.target, default: Screen(name: entry.target)].visits += 1
            case "app":
                if entry.message == "App paused" { leave(entry.at) }
                if entry.message == "App resumed", current != nil { enteredAt = entry.at }
            default:
                guard let name = entry.screen else { break }
                var screen = stats[name] ?? Screen(name: name)
                if entry.category == "tap" { screen.taps += 1 }
                if entry.category == "http" { screen.calls += 1 }
                if entry.isFailedCall { screen.failedCalls += 1 }
                if entry.category == "crash" { screen.crashes += 1 }
                stats[name] = screen
            }
            last = entry.at
        }
        leave(last)
        return stats.values.sorted { ($0.visits, $0.time, $1.name) > ($1.visits, $1.time, $0.name) }
    }

    private func isEmptySuccess(_ log: ApiLog) -> Bool {
        guard options.includeBodies, (200..<300).contains(log.statusCode), log.statusCode != 204, log.method != "HEAD" else { return false }
        switch log.response?.body {
        case nil, .null?: return log.response?.sizeBytes == 0 // otherwise it was not read (binary)
        case .array(let items)?: return items.isEmpty
        case .object(let fields)?: return fields.isEmpty
        case let body?: return ["", "[]", "{}", "null", "\"\""].contains(body.text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func findProblems() -> [String] {
        var out: [String] = []
        let crashes = self.crashes
        for crash in crashes.reversed().prefix(ReportBuilder.maxFindings) {
            let kind = crash.data?["fatal"] == .bool(true) ? "Crash" : crash.data?["handled"] == .bool(true) ? "Reported error" : "Error"
            out.append("\(kind): \(crash.message)\(on(crash.screen)) at \(local(crash.at))")
        }
        if crashes.count > ReportBuilder.maxFindings { out.append("…and \(crashes.count - ReportBuilder.maxFindings) more crashes/errors.") }
        for launch in launches where launch.ended == "in_use" {
            out.append("App stopped while in use at \(local(launch.end))\(on(launch.lastScreen)): no crash was caught, so likely a "
                + "watchdog or out-of-memory kill, or a force quit.")
        }
        if !outages.isEmpty {
            let failed = entries.filter { $0.noInternet == true }.count
            let total = outages.reduce(0) { $0 + $1.to.timeIntervalSince($1.from) }
            out.append("No internet \(outages.count == 1 ? "once" : "\(outages.count) times"), for about \(formatDuration(total)) in all"
                + (failed == 0 ? "." : ": \(failed) API \(failed == 1 ? "call" : "calls") failed during that time."))
        }
        out += grouped(entries.filter { $0.isFailedCall }.reversed().map { entry in
            let data = entry.data ?? [:]
            let status = data.integer("status_code")
            return ("\(data["method"]?.text ?? "") \(data["url"]?.text ?? "") → \(status == 0 ? "no response" : String(status))", entry.at, data["error"]?.text)
        }, "failed")
        out += grouped(calls.filter(isEmptySuccess).map { ("\($0.method) \($0.url.beforeQuery) → \($0.statusCode)", $0.at, nil) }, "returned no data")
        if out.isEmpty { out.append("No crashes, failed API calls, empty responses or unexpected stops in this period.") }
        if !screens.contains(where: { $0.visits > 0 }) { out.append("Setup: no screens recorded. Call ApiStudio.trackScreen(_:).") }
        return out
    }

    /// `items` are newest first.
    private func grouped(_ items: [(key: String, at: Date, error: String?)], _ what: String) -> [String] {
        var order: [String] = []
        var groups: [String: [(key: String, at: Date, error: String?)]] = [:]
        for item in items {
            if groups[item.key] == nil { order.append(item.key) }
            groups[item.key, default: []].append(item)
        }
        let sorted = order.enumerated().sorted {
            (groups[$0.element]!.count, $1.offset) > (groups[$1.element]!.count, $0.offset)
        }.map { groups[$0.element]! }
        var out = sorted.prefix(ReportBuilder.maxFindings).map { list in
            "\(list[0].key) \(what)\(list.count > 1 ? " ×\(list.count)" : ""), last at \(local(list[0].at))\(list[0].error.map { ": \($0)" } ?? "")"
        }
        if sorted.count > ReportBuilder.maxFindings { out.append("…and \(sorted.count - ReportBuilder.maxFindings) more endpoints.") }
        return out
    }

    // MARK: Output

    private func on(_ screen: String?) -> String { screen.map { " on \($0)" } ?? "" }

    private func local(_ date: Date) -> String { ReportBuilder.local(date, "yyyy-MM-dd HH:mm:ss") }

    private static func local(_ date: Date, _ format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    private static func json(_ launch: Launch) -> JSONValue {
        [
            "session_id": .string(launch.session), "started_at": .string(ISO8601.string(from: launch.start)),
            "ended_at": .string(ISO8601.string(from: launch.end)), "events": .int(Int64(launch.events)), "crashes": .int(Int64(launch.crashes)),
            "failed_api_calls": .int(Int64(launch.failedCalls)), "last_screen": launch.lastScreen.map(JSONValue.string) ?? .null,
            "ended": .string(launch.ended),
        ]
    }

    private static func json(_ screen: Screen) -> JSONValue {
        [
            "screen": .string(screen.name), "visits": .int(Int64(screen.visits)), "time_on_screen_ms": .int(Int64(screen.time * 1000)),
            "taps": .int(Int64(screen.taps)), "api_calls": .int(Int64(screen.calls)),
            "failed_api_calls": .int(Int64(screen.failedCalls)), "crashes": .int(Int64(screen.crashes)),
        ]
    }

    private func fields(_ value: JSONValue?) -> String {
        guard case .object(let fields)? = value else { return "" }
        return fields.sorted { $0.key < $1.key }.filter { $0.value != .null && $0.value != "" }.map { "\($0.key): \($0.value.text)" }.joined(separator: "\n")
    }

    private func layout(note: String?, findings: [String]) -> [ReportBlock] {
        var blocks: [ReportBlock] = []
        func add(_ kind: ReportBlock.Kind, _ text: String) {
            if !text.isEmpty { blocks.append(ReportBlock(kind: kind, text: text)) }
        }
        add(.title, "Problem report")
        if let note = note { add(.text, "“\(note)”") }
        add(.text, "Made \(local(now)), covering \(from.map { "the time since \(local($0))" } ?? "everything stored on the device").")
        add(.heading, "Key findings")
        findings.forEach { add(.bullet, $0) }
        let custom = fields(context["custom"])
        if !custom.isEmpty {
            add(.heading, "App details")
            add(.code, custom)
        }
        add(.heading, "App, device and user")
        var sdk = ""
        if case .object(let info)? = context["sdk"] { sdk = "sdk: \(info["name"]?.text ?? "") \(info["version"]?.text ?? "")" }
        add(.code, [fields(context["app"]), fields(context["device"]), fields(context["user"]), "session: \(session)", sdk]
            .filter { !$0.isEmpty }.joined(separator: "\n"))
        add(.heading, "Launches (\(launches.count), oldest first)")
        let endings = ["current": "this report was made here", "background": "closed from the background",
                       "after_crash": "ended right after a crash or error", "in_use": "STOPPED WHILE IN USE"]
        for launch in launches {
            add(.bullet, "\(local(launch.start)) to \(local(launch.end)): \(launch.events) events, \(launch.crashes) crashes/errors, "
                + "\(launch.failedCalls) failed API calls\(launch.lastScreen.map { ", last screen \($0)" } ?? ""); \(endings[launch.ended] ?? "end not known")")
        }
        add(.heading, "Screens (\(screens.count), most visited first)")
        for screen in screens {
            add(.bullet, "\(screen.name): \(screen.visits) visits, \(screen.time == 0 ? "0s" : formatDuration(screen.time)), \(screen.taps) taps, "
                + "\(screen.calls) API calls (\(screen.failedCalls) failed), \(screen.crashes) crashes/errors")
        }
        add(.heading, "Timeline (\(entries.count), oldest first)")
        add(.code, entries.map { entry in
            "\(local(entry.at))  \(entry.category.padding(toLength: max(10, entry.category.count), withPad: " ", startingAt: 0))  \(entry.message)"
                + (entry.screen.map { "  [\($0)]" } ?? "") + (entry.noInternet == true ? "  (no internet)" : "")
        }.joined(separator: "\n"))
        let crashes = self.crashes
        if !crashes.isEmpty { add(.heading, "Crashes and errors (\(crashes.count))") }
        for crash in crashes {
            add(.text, "\(local(crash.at))\(on(crash.screen)): \(crash.message)")
            let data = crash.data ?? [:]
            add(.code, [data["stack_trace"]?.text, data["tags"].map { "tags: \($0.text)" }, data["extra"].map { "extra: \($0.text)" }]
                .compactMap { $0 }.joined(separator: "\n"))
        }
        add(.heading, "API calls (newest \(calls.count))")
        for call in calls {
            let offline = call.status == "error" && hadNoInternet(call.at, status: call.statusCode, durationMs: call.durationMs)
            add(.text, "\(local(call.at))  \(call.method) \(call.url) → \(call.statusCode == 0 ? "no response" : String(call.statusCode)) "
                + "(\(call.durationMs) ms)\(offline ? " (no internet)" : "")")
            var lines = call.error.map { ["error: \($0)"] } ?? []
            for (name, part) in [("request", call.request), ("response", call.response)] {
                if let headers = part?.headers, !headers.isEmpty { lines.append("\(name) headers: \(JSONValue.object(headers.mapValues(JSONValue.string)).text)") }
                if let body = part?.body, body != .null { lines.append("\(name) body: \(body.stringValue ?? body.json(pretty: true))") }
            }
            add(.code, lines.joined(separator: "\n"))
        }
        return blocks
    }

    private static func text(_ blocks: [ReportBlock]) -> String {
        blocks.map { block in
            switch block.kind {
            case .title: return "API Studio: \(block.text)\n\(String(repeating: "=", count: 60))"
            case .heading: return "\n\(block.text.uppercased())\n\(String(repeating: "-", count: 60))"
            case .bullet: return "• \(block.text)"
            case .text, .code: return block.text
            }
        }.joined(separator: "\n")
    }
}

private extension TrailEntry {
    var at: Date { ISO8601.date(from: timestamp) ?? .distantPast }
    var isFailedCall: Bool { category == "http" && level == "error" }
    var target: String { data?["to"]?.stringValue ?? message.navigationTarget }
}

private extension ApiLog {
    var at: Date { ISO8601.date(from: timestamp) ?? .distantPast }
}

private extension Dictionary where Key == String, Value == JSONValue {
    func integer(_ key: String) -> Int {
        if case .int(let value)? = self[key] { return Int(value) }
        return 0
    }
}

/// Draws a report on A4 pages with the system fonts, so every language the device can show works.
enum ReportPDF {
    static func render(_ blocks: [ReportBlock]) -> Data {
        let content = NSMutableAttributedString()
        for block in blocks {
            let text = block.kind == .bullet ? "•  \(block.text)" : block.text
            content.append(NSAttributedString(string: text + "\n", attributes: attributes(block.kind)))
        }
        let output = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let consumer = CGDataConsumer(data: output), let pdf = CGContext(consumer: consumer, mediaBox: &page, nil) else { return Data() }
        let framesetter = CTFramesetterCreateWithAttributedString(content)
        let area = CGPath(rect: page.insetBy(dx: 36, dy: 36), transform: nil)
        var position = 0
        var number = 1
        repeat {
            pdf.beginPDFPage(nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: position, length: 0), area, nil)
            CTFrameDraw(frame, pdf)
            let footer = CTLineCreateWithAttributedString(NSAttributedString(string: "\(number)", attributes: attributes(.code)))
            pdf.textPosition = CGPoint(x: 550, y: 18)
            CTLineDraw(footer, pdf)
            pdf.endPDFPage()
            let drawn = CTFrameGetVisibleStringRange(frame).length
            if drawn == 0 { break }
            position += drawn
            number += 1
        } while position < content.length
        pdf.closePDF()
        return output as Data
    }

    private static func attributes(_ kind: ReportBlock.Kind) -> [NSAttributedString.Key: Any] {
        let font: CTFont
        var before: CGFloat = 3
        switch kind {
        case .title: font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 20, nil)
        case .heading:
            font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 13, nil)
            before = 14
        case .code:
            font = CTFontCreateWithName("Menlo-Regular" as CFString, 7.5, nil)
            before = 0
        case .text, .bullet: font = CTFontCreateWithName("HelveticaNeue" as CFString, 9.5, nil)
        }
        var lineSpacing: CGFloat = 1.5
        let size = MemoryLayout<CGFloat>.size
        let style = withUnsafePointer(to: &before) { beforePointer in
            withUnsafePointer(to: &lineSpacing) { spacingPointer in
                CTParagraphStyleCreate([
                    CTParagraphStyleSetting(spec: .paragraphSpacingBefore, valueSize: size, value: beforePointer),
                    CTParagraphStyleSetting(spec: .lineSpacingAdjustment, valueSize: size, value: spacingPointer),
                ], 2)
            }
        }
        return [NSAttributedString.Key(kCTFontAttributeName as String): font, NSAttributedString.Key(kCTParagraphStyleAttributeName as String): style]
    }
}
