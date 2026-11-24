import XCTest
@testable import ApiStudio

final class UploaderTests: XCTestCase {
    func testClassificationFollowsTheProtocol() {
        for status in [200, 201, 202, 204, 299] { XCTAssertEqual(classify(status), .accepted, "\(status)") }
        for status in [400, 404, 410, 422] { XCTAssertEqual(classify(status), .dropped, "\(status)") }
        XCTAssertEqual(classify(413), .tooLarge)
        for status in [401, 403, 408, 429, 500, 502, 503, 504, 302] { XCTAssertEqual(classify(status), .retryLater, "\(status)") }
        XCTAssertEqual(classify(nil), .retryLater)
    }

    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_000)
    }

    private func makeUploader(_ transport: FakeTransport, batchSize: Int = 50, clock: Clock = Clock(),
                              items: Int) -> (Uploader<ApiLog>, PersistentQueue<ApiLog>, DispatchQueue) {
        let work = DispatchQueue(label: "test.work")
        let queue = PersistentQueue<ApiLog>(fileURL: nil, maxSize: 500, workQueue: work)
        let uploader = Uploader(url: URL(string: "https://ingest.test/api/v1/logs/batch")!, apiKey: "k",
                                transport: transport, queue: queue, wrapKey: "logs", batchSize: batchSize,
                                shrink: ApiStudioClient.shrinkLog, workQueue: work, now: { clock.now })
        work.sync { for index in 0..<items { queue.push(sampleLog(index)) } }
        return (uploader, queue, work)
    }

    private func flush(_ uploader: Uploader<ApiLog>, on work: DispatchQueue, force: Bool = false) {
        let done = expectation(description: "flush")
        work.async { uploader.flush(force: force) { done.fulfill() } }
        wait(for: [done], timeout: 5)
    }

    func testSendsInBatchesWithAuthAndOneContentType() {
        let transport = FakeTransport()
        let (uploader, queue, work) = makeUploader(transport, items: 120)
        flush(uploader, on: work)
        XCTAssertEqual(transport.batchSizes, [50, 50, 20])
        XCTAssertEqual(work.sync { queue.count }, 0)
        let headers = transport.sent[0].headers
        XCTAssertEqual(headers, ["Content-Type": "application/json", "Authorization": "Bearer k"])
    }

    func testPermanentFailuresAreDroppedSoTheQueueMovesOn() {
        let transport = FakeTransport(statuses: [422, 400, 202])
        let (uploader, queue, work) = makeUploader(transport, batchSize: 1, items: 3)
        flush(uploader, on: work)
        XCTAssertEqual(transport.sent.count, 3)
        XCTAssertEqual(work.sync { queue.count }, 0)
    }

    func testTemporaryFailuresKeepItemsAndBackOffDoubling() {
        let clock = Clock()
        let transport = FakeTransport(statuses: [503, nil, 401, 429])
        let (uploader, queue, work) = makeUploader(transport, clock: clock, items: 2)

        flush(uploader, on: work)
        XCTAssertEqual(work.sync { queue.count }, 2)
        XCTAssertEqual(work.sync { uploader.retryAt }, clock.now.addingTimeInterval(1))

        // Inside the backoff window nothing is sent unless forced.
        flush(uploader, on: work)
        XCTAssertEqual(transport.sent.count, 1)

        clock.now = clock.now.addingTimeInterval(1)
        flush(uploader, on: work) // network error
        XCTAssertEqual(work.sync { uploader.retryAt }, clock.now.addingTimeInterval(2))
        flush(uploader, on: work, force: true) // 401
        XCTAssertEqual(work.sync { uploader.retryAt }, clock.now.addingTimeInterval(4))
        flush(uploader, on: work, force: true) // 429
        XCTAssertEqual(work.sync { uploader.retryAt }, clock.now.addingTimeInterval(8))
        XCTAssertEqual(work.sync { queue.count }, 2)

        flush(uploader, on: work, force: true) // 202
        XCTAssertEqual(work.sync { queue.count }, 0)
        XCTAssertNil(work.sync { uploader.retryAt })
    }

    func testBackoffIsCappedAtFiveMinutes() {
        let clock = Clock()
        let transport = FakeTransport()
        transport.fallback = 500
        let (uploader, _, work) = makeUploader(transport, clock: clock, items: 1)
        for _ in 0..<20 { flush(uploader, on: work, force: true) }
        XCTAssertEqual(work.sync { uploader.retryAt }, clock.now.addingTimeInterval(300))
    }

    func testTooLargeSplitsThenShrinksThenDrops() {
        // 4 items: 413 → halve to 2 → 1 → shrink the first → drop it; then 1 accepted (size resets to 4) and the last 2.
        let transport = FakeTransport(statuses: [413, 413, 413, 413])
        let (uploader, queue, work) = makeUploader(transport, batchSize: 4, items: 4)
        flush(uploader, on: work)
        XCTAssertEqual(transport.batchSizes, [4, 2, 1, 1, 1, 2])
        let shrunk = (transport.sent[3].json["logs"] as? [[String: Any]])?.first
        XCTAssertEqual(shrunk?["is_truncated"] as? Bool, true)
        XCTAssertNil((shrunk?["request"] as? [String: Any])?["body"])
        XCTAssertEqual(work.sync { queue.count }, 0)
        XCTAssertEqual(work.sync { uploader.batchSize }, 4, "batch size resets after a success")
    }

    func testShrinkErrorTerminates() {
        var event = ErrorEvent(exceptionType: "E", message: nil, stackTrace: nil, fatal: false, handled: true,
                               timestamp: "t", breadcrumbs: (0..<50).map { Breadcrumb(category: "log", data: ["i": .int(Int64($0))]) },
                               extra: ["a": 1])
        event = ApiStudioClient.shrinkError(event)!
        XCTAssertEqual(event.breadcrumbs?.count, 10)
        XCTAssertNil(event.extra)
        XCTAssertTrue(event.breadcrumbs!.allSatisfy { $0.data == nil })
        XCTAssertNil(ApiStudioClient.shrinkError(event))
        XCTAssertNil(ApiStudioClient.shrinkLog(ApiStudioClient.shrinkLog(sampleLog())!))
    }

    func testClientUsesProtocolBatchSizesAndSendsErrorsFirst() {
        let transport = FakeTransport()
        let client = makeClient(transport: transport)
        for index in 0..<60 { client.workQueue.async { client.logQueue.push(sampleLog(index)) } }
        for _ in 0..<25 { client.capture(type: "E", message: nil, stack: [], context: CaptureContext()) }
        let done = expectation(description: "flush")
        client.flush { done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(transport.sent.map { $0.url.path },
                       ["/api/v1/errors/batch", "/api/v1/errors/batch", "/api/v1/logs/batch", "/api/v1/logs/batch"])
        XCTAssertEqual(transport.batchSizes, [20, 5, 50, 10])
        XCTAssertEqual(transport.sent[0].url.absoluteString, "https://ingest.apistudio.test/api/v1/errors/batch")
    }

    func testQueueSurvivesRestartAndDropsOldest() throws {
        let directory = temporaryDirectory()
        let file = directory.appendingPathComponent("logs.json")
        let work = DispatchQueue(label: "test.queue")
        let first = PersistentQueue<ApiLog>(fileURL: file, maxSize: 3, workQueue: work)
        work.sync {
            for index in 0..<5 { first.push(sampleLog(index)) }
            first.persistNow()
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        let second = PersistentQueue<ApiLog>(fileURL: file, maxSize: 3, workQueue: work)
        let urls: [String] = work.sync {
            second.push(sampleLog(9)) // queued before the load: goes after the saved items
            second.load()
            return second.peek(10).map { $0.url }
        }
        XCTAssertEqual(urls, ["https://shop.test/items/3", "https://shop.test/items/4", "https://shop.test/items/9"])

        work.sync {
            second.drop(3)
            second.persistNow()
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "an empty queue removes its file")

        try Data("not json".utf8).write(to: file)
        let corrupt = PersistentQueue<ApiLog>(fileURL: file, maxSize: 3, workQueue: work)
        XCTAssertEqual(work.sync { corrupt.load(); return corrupt.count }, 0)
    }
}
