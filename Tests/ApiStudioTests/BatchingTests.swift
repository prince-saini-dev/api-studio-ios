import XCTest
@testable import ApiStudio

/// Upload batching on real time with short intervals and wide margins: what matters is the number
/// of upload requests a burst of app calls costs, not exact timings.
final class BatchingTests: XCTestCase {
    /// Records log/error batch sizes; each upload takes `latency` like a real round trip.
    private final class SlowTransport: Transport {
        private let lock = NSLock()
        private var logs: [Int] = []
        private var errors: [Int] = []
        let latency: TimeInterval

        init(latency: TimeInterval = 0.05) {
            self.latency = latency
        }

        var logBatches: [Int] { lock.lock(); defer { lock.unlock() }; return logs }
        var errorBatches: [Int] { lock.lock(); defer { lock.unlock() }; return errors }

        func post(url: URL, headers: [String: String], body: Data, completion: @escaping (Int?) -> Void) {
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            lock.lock()
            if let items = json["logs"] as? [Any] { logs.append(items.count) }
            if let items = json["events"] as? [Any] { errors.append(items.count) }
            lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + latency) { completion(202) }
        }
    }

    private var transport: SlowTransport!
    private var client: ApiStudioClient?

    override func setUp() {
        super.setUp()
        transport = SlowTransport()
    }

    override func tearDown() {
        client?.stop()
        client = nil
        super.tearDown()
    }

    private func start(interval: TimeInterval) -> ApiStudioClient {
        let client = makeClient(transport: transport) {
            $0.flushInterval = interval
            $0.captureNetwork = false
        }
        self.client = client
        client.start()
        wait(0.1) // the empty start-up flush
        return client
    }

    private func call(_ client: ApiStudioClient, _ index: Int, status: Int = 200) {
        client.record(RecordedRequest(method: "GET", url: "https://api.shop.test/v1/master/table\(index)",
                                      startedAt: Date(), durationMs: 120, statusCode: status))
    }

    private func wait(_ seconds: TimeInterval) {
        let done = expectation(description: "wait")
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { done.fulfill() }
        XCTWaiter().wait(for: [done], timeout: seconds + 5)
    }

    func testFiftyCallSyncCostsOneOrTwoUploads() {
        // The window is wide so a slow CI machine still fits the 50-call
        // sync (about 1 s here) inside one or two of them.
        let client = start(interval: 4)
        for index in 0..<50 {
            call(client, index)
            Thread.sleep(forTimeInterval: 0.02)
        }
        wait(6)
        XCTAssertLessThanOrEqual(transport.logBatches.count, 2, "batches \(transport.logBatches)")
        XCTAssertEqual(transport.logBatches.reduce(0, +), 50)
    }

    func testFiftyCallsAtOnceGoAsOneFullBatch() {
        let client = start(interval: 60)
        for index in 0..<50 { call(client, index) }
        wait(0.6)
        XCTAssertEqual(transport.logBatches, [50])
    }

    func testFailedCallIsSentWithinTwoSecondsWithWaitingLogs() {
        let client = start(interval: 60)
        call(client, 1)
        call(client, 2, status: 500)
        wait(1.2)
        XCTAssertEqual(transport.logBatches, [])
        wait(1.5)
        XCTAssertEqual(transport.logBatches, [2])
    }

    func testErrorIsSentAtOnceWithTheCallsThatLedToIt() {
        let client = start(interval: 60)
        call(client, 1)
        call(client, 2)
        client.captureError(NSError(domain: "Checkout", code: 1), context: CaptureContext(), callStack: [])
        wait(0.6)
        XCTAssertEqual(transport.errorBatches, [1])
        XCTAssertEqual(transport.logBatches, [2])
    }

    func testNothingIsSentBeforeStart() {
        let client = makeClient(transport: transport) { $0.flushInterval = 1 }
        self.client = client
        call(client, 1, status: 500)
        wait(1.5)
        XCTAssertEqual(transport.logBatches, [])
    }
}
