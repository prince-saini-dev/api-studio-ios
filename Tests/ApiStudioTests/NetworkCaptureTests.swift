import XCTest
@testable import ApiStudio

/// Stands in for the network: the forwarder's session sends every request here.
final class StubURLProtocol: URLProtocol {
    struct Reply {
        var status = 200
        var headers = ["Content-Type": "application/json"]
        var body = Data(#"{"ok":true,"access_token":"server-secret"}"#.utf8)
        var error: Error?
    }

    static var reply = Reply()
    static var seen: [URLRequest] = []
    static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        StubURLProtocol.lock.lock()
        let reply = StubURLProtocol.reply
        StubURLProtocol.seen.append(request)
        StubURLProtocol.lock.unlock()
        if let error = reply.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class NetworkCaptureTests: XCTestCase {
    var client: ApiStudioClient!

    override func setUp() {
        super.setUp()
        let forwarding = URLSessionConfiguration.ephemeral
        forwarding.protocolClasses = [StubURLProtocol.self]
        Forwarder.configuration = forwarding
        StubURLProtocol.reply = .init()
        StubURLProtocol.seen = []
        client = makeClient { $0.ignoreURLs = ["/health"] }
        ApiStudioURLProtocol.register(client)
    }

    override func tearDown() {
        ApiStudioURLProtocol.unregister(client)
        Forwarder.configuration = .default
        super.tearDown()
    }

    private func session() -> URLSession {
        URLSession(configuration: ApiStudio.configure(.ephemeral))
    }

    @discardableResult
    private func send(_ request: URLRequest, with session: URLSession? = nil) -> (Data?, URLResponse?, Error?) {
        let done = expectation(description: "request")
        var result: (Data?, URLResponse?, Error?) = (nil, nil, nil)
        (session ?? self.session()).dataTask(with: request) { data, response, error in
            result = (data, response, error)
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 5)
        return result
    }

    private func logs() -> [ApiLog] {
        // record() runs after the response is delivered, so wait for it to reach the queue.
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            let logs = client.workQueue.sync { client.logQueue.peek(100) }
            if !logs.isEmpty { return logs }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return []
    }

    func testCapturesARequestAndPassesTheResponseThrough() throws {
        var request = URLRequest(url: URL(string: "https://shop.test/api/login?token=abc&page=2")!)
        request.httpMethod = "POST"
        request.setValue("Bearer user-token", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"email":"a@b.c","password":"hunter2"}"#.utf8)

        let (data, response, error) = send(request)
        XCTAssertNil(error)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(data, StubURLProtocol.reply.body, "the app gets the real response, unredacted")
        XCTAssertEqual(StubURLProtocol.seen.first?.value(forHTTPHeaderField: "Authorization"), "Bearer user-token")

        let log = try XCTUnwrap(logs().first)
        XCTAssertEqual(log.method, "POST")
        XCTAssertEqual(log.statusCode, 200)
        XCTAssertEqual(log.status, "success")
        XCTAssertEqual(log.url, "https://shop.test/api/login?token=\(Redactor.redacted)&page=2")
        XCTAssertEqual(log.request?.headers?["Authorization"], Redactor.redacted)
        XCTAssertEqual(log.request?.body, ["email": "a@b.c", "password": .string(Redactor.redacted)])
        XCTAssertEqual(log.response?.body, ["ok": true, "access_token": .string(Redactor.redacted)])
        XCTAssertEqual(log.response?.sizeBytes, StubURLProtocol.reply.body.count)
        XCTAssertEqual(client.crashContext()?.breadcrumbs.last?.message, "POST https://shop.test/api/login 200")
    }

    func testUploadTaskBodyStreamIsCapturedAndStillSent() throws {
        var request = URLRequest(url: URL(string: "https://shop.test/upload")!)
        request.httpMethod = "PUT"
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        request.httpBodyStream = InputStream(data: Data("hello body".utf8))
        send(request)
        let log = try XCTUnwrap(logs().first)
        XCTAssertEqual(log.request?.body, "hello body")
        XCTAssertEqual(log.request?.sizeBytes, 10)
    }

    func testServerErrorAndNetworkFailure() throws {
        StubURLProtocol.reply.status = 500
        send(URLRequest(url: URL(string: "https://shop.test/checkout")!))
        XCTAssertEqual(logs().first?.status, "error")
        XCTAssertEqual(logs().first?.statusCode, 500)

        client.workQueue.sync { client.logQueue.drop(100) }
        StubURLProtocol.reply.error = URLError(.notConnectedToInternet)
        let (_, _, error) = send(URLRequest(url: URL(string: "https://shop.test/offline")!))
        XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        let log = try XCTUnwrap(logs().first)
        XCTAssertEqual(log.statusCode, 0, "no response is status 0")
        XCTAssertEqual(log.status, "error")
        XCTAssertNotNil(log.error)
    }

    func testLargeAndBinaryResponses() throws {
        StubURLProtocol.reply.headers = ["Content-Type": "text/plain"]
        StubURLProtocol.reply.body = Data(repeating: 66, count: 70 * 1024)
        let (data, _, _) = send(URLRequest(url: URL(string: "https://shop.test/big")!))
        XCTAssertEqual(data?.count, 70 * 1024, "the app still gets the whole body")
        let big = try XCTUnwrap(logs().first)
        XCTAssertTrue(big.isTruncated)
        XCTAssertEqual(big.response?.sizeBytes, 70 * 1024)
        XCTAssertEqual(big.response?.body?.stringValue?.count, 64 * 1024 + 1)

        client.workQueue.sync { client.logQueue.drop(100) }
        StubURLProtocol.reply.headers = ["Content-Type": "image/png"]
        StubURLProtocol.reply.body = Data([0x89, 0x50, 0x4e, 0x47])
        send(URLRequest(url: URL(string: "https://shop.test/logo.png")!))
        let image = try XCTUnwrap(logs().first)
        XCTAssertNil(image.response?.body)
        XCTAssertEqual(image.response?.sizeBytes, 4)
    }

    func testSkipsOwnUploadsIgnoredURLsAndNonHTTP() {
        XCTAssertFalse(ApiStudioURLProtocol.canInit(with: URLRequest(url: URL(string: "https://ingest.apistudio.test/api/v1/logs/batch")!)))
        XCTAssertFalse(ApiStudioURLProtocol.canInit(with: URLRequest(url: URL(string: "https://shop.test/health")!)))
        XCTAssertFalse(ApiStudioURLProtocol.canInit(with: URLRequest(url: URL(string: "file:///tmp/x")!)))
        XCTAssertTrue(ApiStudioURLProtocol.canInit(with: URLRequest(url: URL(string: "https://shop.test/x")!)))

        let marked = (URLRequest(url: URL(string: "https://shop.test/x")!) as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        URLProtocol.setProperty(true, forKey: ApiStudioURLProtocol.handledKey, in: marked)
        XCTAssertFalse(ApiStudioURLProtocol.canInit(with: marked as URLRequest), "a forwarded request is not taken twice")

        send(URLRequest(url: URL(string: "https://shop.test/health")!))
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(client.workQueue.sync { client.logQueue.count }, 0)
    }

    func testConfigureIsIdempotentAndGoesFirst() {
        let configuration = URLSessionConfiguration.ephemeral
        ApiStudio.configure(configuration)
        ApiStudio.configure(configuration)
        let classes = configuration.protocolClasses ?? []
        XCTAssertTrue(classes.first == ApiStudioURLProtocol.self)
        XCTAssertEqual(classes.filter { $0 == ApiStudioURLProtocol.self }.count, 1)
    }

    func testSharedSessionIsCapturedAfterRegister() throws {
        send(URLRequest(url: URL(string: "https://shop.test/shared")!), with: .shared)
        XCTAssertEqual(logs().first?.url, "https://shop.test/shared")
    }

    func testNothingIsCapturedAfterUnregister() {
        ApiStudioURLProtocol.unregister(client)
        XCTAssertFalse(ApiStudioURLProtocol.canInit(with: URLRequest(url: URL(string: "https://shop.test/x")!)))
    }
}
