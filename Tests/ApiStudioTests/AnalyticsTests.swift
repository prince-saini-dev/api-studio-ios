import XCTest
@testable import ApiStudio

final class AnalyticsTests: XCTestCase {
    private var now = Date(timeIntervalSince1970: 1_766_311_200) // 2025-12-21T10:00:00Z

    private func makeAnalyticsClient(_ transport: FakeTransport, defaults: UserDefaults? = nil) -> ApiStudioClient {
        let defaults = defaults ?? UserDefaults(suiteName: "apistudio-tests-\(UUID().uuidString)")!
        return makeClient(transport: transport, defaults: defaults, now: { [unowned self] in self.now }) {
            $0.analytics = true
            $0.flushInterval = 60
        }
    }

    /// Twice: events queued while the launch flush is in flight wait for the next one.
    private func flush(_ client: ApiStudioClient) {
        for _ in 0..<2 {
            let done = expectation(description: "flush")
            client.flush { done.fulfill() }
            wait(for: [done], timeout: 5)
        }
    }

    private func events(_ transport: FakeTransport) -> [[String: Any]] {
        transport.sent.filter { $0.url.path == "/api/v1/analytics/events" }
            .flatMap { ($0.json["events"] as? [[String: Any]]) ?? [] }
    }

    func testSendsASessionScreensAndTheAppsOwnEvents() {
        let transport = FakeTransport()
        let client = makeAnalyticsClient(transport)
        client.start()
        client.trackScreen("HomeViewController")
        client.trackEvent("purchase", parameters: ["plan": "pro", "amount": 499])
        flush(client)
        client.stop()

        let sent = events(transport)
        XCTAssertEqual(sent.map { $0["event_name"] as? String }, ["session_start", "screen_view", "purchase"])
        XCTAssertEqual((sent[0]["parameters"] as? [String: Any])?["sdk"] as? String, "ios")
        XCTAssertEqual(sent[1]["screen_name"] as? String, "HomeViewController")
        XCTAssertEqual(sent[2]["screen_name"] as? String, "HomeViewController")
        XCTAssertEqual((sent[2]["parameters"] as? [String: Any])?["plan"] as? String, "pro")
        XCTAssertEqual((sent[2]["parameters"] as? [String: Any])?["amount"] as? Int, 499)
        let session = sent[0]["session_id"] as? String
        let user = sent[0]["anonymous_user_id"] as? String
        XCTAssertNotNil(session)
        XCTAssertEqual(user, client.installId)
        for event in sent {
            XCTAssertEqual(event["session_id"] as? String, session)
            XCTAssertEqual(event["anonymous_user_id"] as? String, user)
            XCTAssertEqual(event["timestamp"] as? String, "2025-12-21T10:00:00.000Z")
            XCTAssertFalse((event["id"] as? String ?? "").isEmpty)
        }
    }

    func testSendsNothingWhenTurnedOff() {
        let transport = FakeTransport()
        let client = makeClient(transport: transport)
        client.start()
        client.trackEvent("purchase")
        flush(client)
        client.stop()
        XCTAssertTrue(events(transport).isEmpty)
    }

    func testIgnoresARepeatOfTheScreenOnTopAndEmptyNames() {
        let transport = FakeTransport()
        let client = makeAnalyticsClient(transport)
        client.start()
        for name in ["Home", "Home", "  ", "Cart", "Home"] { client.trackScreen(name) }
        client.trackEvent("   ")
        flush(client)
        client.stop()
        let screens = events(transport).filter { $0["event_name"] as? String == "screen_view" }.map { $0["screen_name"] as? String }
        XCTAssertEqual(screens, ["Home", "Cart", "Home"])
        XCTAssertEqual(events(transport).count, 4)
    }

    func testANewSessionStartsOnlyAfter30MinutesInTheBackground() {
        let transport = FakeTransport()
        let client = makeAnalyticsClient(transport)
        client.start()
        let first = client.analytics.sessionId
        client.onBackground()
        now += 10 * 60
        client.onForeground()
        XCTAssertEqual(client.analytics.sessionId, first)

        client.onBackground()
        now += 30 * 60
        client.onForeground()
        XCTAssertNotEqual(client.analytics.sessionId, first)
        flush(client)
        client.stop()
        XCTAssertEqual(events(transport).filter { $0["event_name"] as? String == "session_start" }.count, 2)
    }

    func testTheUserStaysTheSameAcrossLaunches() {
        let transport = FakeTransport()
        let defaults = UserDefaults(suiteName: "apistudio-tests-\(UUID().uuidString)")!
        for _ in 0..<2 {
            let client = makeAnalyticsClient(transport, defaults: defaults)
            client.start()
            flush(client)
            client.stop()
        }
        XCTAssertEqual(Set(events(transport).compactMap { $0["anonymous_user_id"] as? String }).count, 1)
    }

    func testParametersAreCleaned() {
        var input: [String: Any?] = ["n": 3, "b": true, "nil": nil, "inf": Double.infinity,
                                     "long": String(repeating: "x", count: 600), "list": [1, 2], "  ": "dropped"]
        for i in 0..<20 { input["k\(i)"] = i } // 26 valid keys; sorted, "nil" is the one cut
        let params = cleanAnalyticsParameters(input)
        XCTAssertEqual(params.count, AnalyticsLimits.maxParameters)
        XCTAssertNil(params["  "])
        XCTAssertEqual(params["b"], .bool(true))
        XCTAssertEqual(params["inf"], .null)
        if case .string(let long)? = params["long"] { XCTAssertEqual(long.count, 500) } else { XCTFail("long") }
    }

    func testEventsStayQueuedAfterAServerErrorAndRejectedOnesAreDropped() {
        let transport = FakeTransport()
        transport.fallback = 503
        let client = makeAnalyticsClient(transport)
        client.start()
        flush(client)
        client.workQueue.sync {}
        XCTAssertEqual(client.analyticsQueue.count, 1)

        transport.fallback = 422
        flush(client)
        client.workQueue.sync {}
        XCTAssertEqual(client.analyticsQueue.count, 0)
        client.stop()
    }
}
