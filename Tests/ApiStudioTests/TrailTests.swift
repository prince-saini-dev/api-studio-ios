import CoreGraphics
import XCTest
@testable import ApiStudio

final class TrailTests: XCTestCase {
    private func trailClient(directory: URL = temporaryDirectory(), apiKey: String = "", transport: FakeTransport = FakeTransport(),
                             trail: ActivityTrailOptions = ActivityTrailOptions(),
                             configure: (inout ApiStudioOptions) -> Void = { _ in }) -> ApiStudioClient {
        var options = ApiStudioOptions()
        options.storageDirectory = directory
        options.captureCrashes = false
        options.captureNetwork = false
        options.app = AppInfo(name: "Shop", version: "2.4.0", build: "118")
        options.activityTrail = trail
        options.activityTrail?.trackConnectivity = false
        configure(&options)
        return ApiStudioClient(apiKey: apiKey, options: options, transport: transport, defaults: UserDefaults(suiteName: "apistudio-\(UUID().uuidString)")!)
    }

    private func call(_ url: String, status: Int = 200, body: JSONValue = ["ok": true]) -> RecordedRequest {
        RecordedRequest(method: "GET", url: url, startedAt: Date(), durationMs: 5, statusCode: status,
                        responseBody: CapturedBody(body: body, sizeBytes: 10, truncated: false))
    }

    private func report(_ client: ApiStudioClient, _ options: ReportOptions = ReportOptions()) throws -> SupportReport {
        let done = DispatchSemaphore(value: 0)
        var result: Result<SupportReport, Error>?
        client.buildSupportReport(options) {
            result = $0
            done.signal()
        }
        _ = done.wait(timeout: .now() + 10)
        return try XCTUnwrap(result).get()
    }

    private func object(_ report: SupportReport) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(report.json.utf8)) as? [String: Any])
    }

    func testWorksWithoutAnApiKeyAndSendsNothing() throws {
        let transport = FakeTransport()
        let client = trailClient(transport: transport)
        client.start()
        client.addBreadcrumb(Breadcrumb(category: "navigation", message: "Cart"))
        client.addBreadcrumb(Breadcrumb(category: "tap", message: "Tapped Pay"))
        client.record(call("https://shop.test/orders?token=sEcReT", status: 500))
        client.capture(type: "Shop.CartError", message: "boom", stack: [], context: CaptureContext())
        let result = try report(client, ReportOptions(note: "कुछ नहीं खुलता"))
        client.stop()
        XCTAssertTrue(transport.sent.isEmpty)
        let timeline = try XCTUnwrap(object(result)["timeline"] as? [[String: Any]])
        XCTAssertEqual(timeline.compactMap { $0["category"] as? String }, ["app", "navigation", "tap", "http", "crash"])
        XCTAssertTrue(result.findings[0].hasPrefix("Reported error: Shop.CartError: boom on Cart"), result.findings[0])
        XCTAssertTrue(result.findings[1].hasPrefix("GET https://shop.test/orders → 500 failed"), result.findings[1])
        XCTAssertFalse(result.json.contains("sEcReT"))
        XCTAssertTrue(result.text.contains("कुछ नहीं खुलता"))
        XCTAssertEqual(result.pdf.prefix(5), Data("%PDF-".utf8))
    }

    func testIsOffByDefaultAndStillUploadsWithAKey() {
        XCTAssertNil(makeClient().trail)
        let client = trailClient(apiKey: "k")
        client.record(call("https://shop.test/a"))
        client.workQueue.sync {}
        XCTAssertEqual(client.logQueue.count, 1)
    }

    func testSurvivesARestartKeepsTheNewest50CallsAndCanBeCleared() throws {
        let directory = temporaryDirectory()
        let first = trailClient(directory: directory)
        for index in 0..<120 { first.record(call("https://shop.test/\(index)", body: .string(String(repeating: "x", count: 20_000)))) }
        first.workQueue.sync {}
        let next = trailClient(directory: directory)
        let result = try report(next, ReportOptions(maxApiLogs: 500))
        XCTAssertEqual(result.apiCalls, 50)
        let newest = try XCTUnwrap((object(result)["api_logs"] as? [[String: Any]])?.first)
        XCTAssertEqual(newest["url"] as? String, "https://shop.test/119")
        XCTAssertLessThan(((newest["response"] as? [String: Any])?["body"] as? String ?? "").count, 8_100)
        next.workQueue.sync { next.trail?.clear() }
        XCTAssertEqual(try report(next).apiCalls, 0)
    }

    func testACrashOfTheLastLaunchBelongsToThatLaunchAndItsScreen() throws {
        let client = trailClient()
        var event = ErrorEvent(exceptionType: "SIGTRAP", fatal: true, handled: false, timestamp: ISO8601.now())
        event.sessionId = "last"
        event.breadcrumbs = [Breadcrumb(category: "navigation", message: "Home → Cart")]
        client.trail?.crash(event)
        let result = try report(client)
        XCTAssertTrue(result.findings[0].hasPrefix("Crash: SIGTRAP on Cart"), result.findings[0])
        XCTAssertEqual((try object(result)["launches"] as? [[String: Any]])?.first?["ended"] as? String, "after_crash")
    }

    func testAHalfWrittenLineDoesNotLoseTheEntriesAroundIt() throws {
        let url = temporaryDirectory().appendingPathComponent("lines.jsonl")
        JSONLines<[Int]>(fileURL: url, max: 10).append([1])
        try (Data(contentsOf: url) + Data("\n[".utf8)).write(to: url)
        let next = JSONLines<[Int]>(fileURL: url, max: 10)
        next.append([2])
        XCTAssertEqual(next.read(), [[1], [2]])
        for index in 0..<100 { next.append([index]) }
        XCTAssertEqual(next.read(), (90..<100).map { [$0] })
        XCTAssertLessThan(try String(contentsOf: url, encoding: .utf8).split(separator: "\n").count, 80)
    }

    func testDropsOldEntriesAndRespectsBeforeSendLog() throws {
        let client = trailClient { $0.beforeSendLog = { _ in nil } }
        client.addBreadcrumb(Breadcrumb(category: "log", message: "old", timestamp: ISO8601.string(from: Date(timeIntervalSinceNow: -8 * 86_400))))
        client.record(call("https://shop.test/private"))
        XCTAssertEqual((try object(report(client))["timeline"] as? [Any])?.count, 0)
    }

    func testRedactsMessagesAndAppDetails() throws {
        var trail = ActivityTrailOptions()
        trail.reportContext = { ["last_sync": "never", "password": "hunter2"] }
        let client = trailClient(trail: trail)
        client.capture(type: "Error", message: #"Bad reply {"token":"abc123"}"#, stack: [], context: CaptureContext())
        let result = try report(client)
        XCTAssertFalse((result.text + result.json).contains("hunter2"))
        XCTAssertFalse((result.text + result.json).contains("abc123"))
        XCTAssertTrue(result.text.contains("last_sync: never"))
    }

    // MARK: Report

    private let start = ISO8601.date(from: "2026-12-14T10:00:00.000Z")!

    private func entry(_ second: Double, _ category: String, _ message: String, level: String? = nil, data: [String: JSONValue]? = nil) -> TrailEntry {
        TrailEntry(timestamp: ISO8601.string(from: start.addingTimeInterval(second)), sessionId: "s1", category: category, message: message, level: level, data: data)
    }

    private func build(_ session: String, _ entries: [TrailEntry]) -> SupportReport {
        ReportBuilder(trail: entries, calls: [], context: ["session_id": .string(session)], options: ReportOptions(), now: start.addingTimeInterval(100)).build()
    }

    func testTellsAnAppThatStoppedInUseFromOneClosedInTheBackground() {
        XCTAssertTrue(build("s2", [entry(0, "app", "App resumed"), entry(1, "tap", "Tapped Pay")]).findings[0].hasPrefix("App stopped while in use"))
        let quiet = [
            [entry(0, "tap", "Tapped Pay"), entry(2, "app", "App paused"), entry(3, "http", "GET /sync 200")],
            [entry(0, "app", "App started"), entry(1, "http", "GET /push 200")],
        ]
        for entries in quiet { XCTAssertTrue(build("s2", entries).findings[0].hasPrefix("No crashes")) }
    }

    func testMarksCallsThatFailedWithoutInternetAndTimesScreensWithoutTheBackground() throws {
        let failed: [String: JSONValue] = ["method": "GET", "url": "/a", "status_code": 0, "duration_ms": 10]
        let result = build("s1", [
            entry(0, "navigation", "Cart", data: ["to": "Cart"]), entry(1, "network", "No internet", data: ["online": false]),
            entry(5, "http", "GET /a failed", level: "error", data: failed), entry(10, "app", "App paused"),
            entry(21, "network", "Internet back", data: ["online": true]), entry(50, "app", "App resumed"),
            entry(55, "http", "GET /a failed", level: "error", data: failed),
        ])
        XCTAssertEqual(result.findings[0], "No internet once, for about 20s in all: 1 API call failed during that time.")
        XCTAssertEqual((try object(result)["screens"] as? [[String: Any]])?.first?["time_on_screen_ms"] as? Int, 15_000)
    }

    func testNotesAnOutageOnceAndWhenTheInternetIsBack() {
        let queue = DispatchQueue(label: "test")
        let trail = ActivityTrail(options: ActivityTrailOptions(), sessionId: "s1", redactor: Redactor(), directory: nil, workQueue: queue)
        var reachable = false
        let tracker = ConnectivityTracker(trail: trail, queue: queue, reach: { _, done in done(reachable) })
        queue.sync {
            tracker.pathChanged(to: "Wi-Fi")
            tracker.onApiCall(url: "https://shop.test/a", statusCode: 0, cancelled: false, startedAt: Date())
            tracker.onApiCall(url: "https://shop.test/b", statusCode: 0, cancelled: false, startedAt: Date())
            reachable = true
            tracker.onApiCall(url: "https://shop.test/a", statusCode: 200, cancelled: false, startedAt: Date())
            tracker.onApiCall(url: "https://shop.test/a", statusCode: 0, cancelled: false, startedAt: Date())
            tracker.stop()
        }
        queue.sync {}
        XCTAssertEqual(queue.sync { trail.readEntries().map { $0.message } }, [
            "No internet, although connected to Wi-Fi", "Internet back (Wi-Fi) after about 1s",
            "Internet was working (Wi-Fi) when the call to shop.test got no response",
        ])
    }

    func testALongReportFlowsOverManyPages() {
        let pdf = ReportPDF.render([ReportBlock(kind: .title, text: "Report"), ReportBlock(kind: .code, text: (0..<1000).map { "line \($0)" }.joined(separator: "\n"))])
        let pages = CGDataProvider(data: pdf as CFData).flatMap(CGPDFDocument.init)?.numberOfPages ?? 0
        XCTAssertGreaterThan(pages, 8)
        XCTAssertLessThan(pages, 20)
    }
}
