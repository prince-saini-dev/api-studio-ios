import XCTest
@testable import ApiStudio

final class RedactionTests: XCTestCase {
    let redactor = Redactor()
    let r = Redactor.redacted

    func testDefaultHeadersAreRedactedCaseInsensitively() {
        let headers = redactor.redactHeaders([
            "Authorization": "Bearer abc", "Cookie": "a=b", "Set-Cookie": "c=d", "X-API-Key": "k",
            "Proxy-Authorization": "p", "Content-Type": "application/json", "X-Access-Token": "t",
        ])!
        XCTAssertEqual(headers["Authorization"], r)
        XCTAssertEqual(headers["Cookie"], r)
        XCTAssertEqual(headers["Set-Cookie"], r)
        XCTAssertEqual(headers["X-API-Key"], r)
        XCTAssertEqual(headers["Proxy-Authorization"], r)
        XCTAssertEqual(headers["Content-Type"], "application/json")
        // Not a default header, and `xaccesstoken` is not a default key.
        XCTAssertEqual(headers["X-Access-Token"], "t")
        XCTAssertNil(redactor.redactHeaders(nil))
    }

    func testBodyKeysMatchIgnoringCaseUnderscoresAndDashes() {
        let body: JSONValue = [
            "user": ["email": "a@b.c", "Password": "hunter2", "accessToken": "x", "refresh-token": "y"],
            "cards": [["card_number": "4111", "CVV": "123", "last4": "1111"]],
            "token": ["nested": "whole value replaced"],
            "count": 3,
        ]
        let expected: JSONValue = [
            "user": ["email": "a@b.c", "Password": .string(r), "accessToken": .string(r), "refresh-token": .string(r)],
            "cards": [["card_number": .string(r), "CVV": .string(r), "last4": "1111"]],
            "token": .string(r),
            "count": 3,
        ]
        XCTAssertEqual(redactor.redactBody(body), expected)
        XCTAssertEqual(redactor.redactBody(.string("password=1")), .string("password=1"))
        XCTAssertNil(redactor.redactBody(nil))
    }

    func testQueryParametersAndURLs() {
        let url = "https://shop.test/api?page=2&api_key=abc&Access-Token=t%20x&q=a+b#frag"
        XCTAssertEqual(redactor.redactURL(url), "https://shop.test/api?page=2&api_key=\(r)&Access-Token=\(r)&q=a+b#frag")
        let query = Redactor.parseQuery(url)!
        XCTAssertEqual(query["q"], "a b")
        XCTAssertEqual(query["Access-Token"], "t x")
        let redacted = redactor.redactQuery(query)!
        XCTAssertEqual(redacted["page"], "2")
        XCTAssertEqual(redacted["api_key"], .string(r))
        XCTAssertEqual(redacted["Access-Token"], .string(r))
        XCTAssertEqual(redactor.redactURL("https://shop.test/plain"), "https://shop.test/plain")
    }

    func testRepeatedQueryKeysBecomeArrays() {
        XCTAssertEqual(Redactor.parseQuery("https://x.test/?tag=a&tag=b&tag=c&flag")!,
                       ["tag": ["a", "b", "c"], "flag": ""])
        XCTAssertNil(Redactor.parseQuery("https://x.test/?"))
    }

    func testCustomKeysAndNoDefaults() {
        let custom = Redactor(headers: ["X-Tenant"], keys: ["otp_code"])
        XCTAssertEqual(custom.redactHeaders(["x-tenant": "1"])?["x-tenant"], r)
        XCTAssertEqual(custom.redactBody(["otpCode": "1234", "password": "p"]), ["otpCode": .string(r), "password": .string(r)])

        let only = Redactor(keys: ["pin"], includeDefaults: false)
        XCTAssertEqual(only.redactBody(["pin": "1", "password": "p"]), ["pin": .string(r), "password": "p"])
        XCTAssertEqual(only.redactHeaders(["Authorization": "a"])?["Authorization"], "a")
    }

    func testBodyCapture() {
        let json = BodyCapture.capture(Data(#" {"a":1,"b":[true,null,1.5]}"#.utf8), contentType: "application/json; charset=utf-8", maxBytes: 100)
        XCTAssertEqual(json.body, ["a": 1, "b": [true, nil, 1.5]])
        XCTAssertEqual(json.sizeBytes, 28)
        XCTAssertFalse(json.truncated)

        let text = BodyCapture.capture(Data("hello".utf8), contentType: nil, maxBytes: 100)
        XCTAssertEqual(text.body, "hello")

        let long = BodyCapture.capture(Data(repeating: 65, count: 10), totalSize: 5000, contentType: "text/plain", maxBytes: 4)
        XCTAssertEqual(long.body, "AAAA…")
        XCTAssertEqual(long.sizeBytes, 5000)
        XCTAssertTrue(long.truncated)

        let binary = BodyCapture.capture(Data([0, 1, 2]), contentType: "image/png", maxBytes: 100)
        XCTAssertNil(binary.body)
        XCTAssertEqual(binary.sizeBytes, 3)

        XCTAssertEqual(BodyCapture.capture(nil, contentType: nil, maxBytes: 10), .none)
        XCTAssertEqual(BodyCapture.capture(Data(), contentType: nil, maxBytes: 10).sizeBytes, 0)
    }

    func testRecordedLogIsRedactedAndShaped() throws {
        let client = makeClient()
        var request = RecordedRequest(method: "post", url: "https://shop.test/login?token=abc&page=1",
                                      startedAt: Date(timeIntervalSince1970: 0), durationMs: 12)
        request.requestHeaders = ["Authorization": "Bearer abc"]
        request.requestBody = CapturedBody(body: ["username": "a", "password": "p"], sizeBytes: 30, truncated: false)
        request.statusCode = 401
        client.record(request)
        let log = try XCTUnwrap(client.workQueue.sync { client.logQueue.peek(1).first })
        XCTAssertEqual(log.method, "POST")
        XCTAssertEqual(log.url, "https://shop.test/login?token=\(r)&page=1")
        XCTAssertEqual(log.queryParams, ["token": .string(r), "page": "1"])
        XCTAssertEqual(log.request?.headers?["Authorization"], r)
        XCTAssertEqual(log.request?.body, ["username": "a", "password": .string(r)])
        XCTAssertEqual(log.status, "error")
        XCTAssertEqual(log.timestamp, "1970-01-01T00:00:00.000Z")
        XCTAssertEqual(log.sdk, SdkInfo(name: "api_studio.ios", version: ApiStudio.sdkVersion, platform: "ios"))
        XCTAssertNotNil(log.device?.installId)

        // The wire format uses the protocol's snake_case names.
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(log)) as? [String: Any])
        XCTAssertEqual(json["status_code"] as? Int, 401)
        XCTAssertEqual(json["duration_ms"] as? Int, 12)
        XCTAssertEqual(json["is_truncated"] as? Bool, false)
        XCTAssertNotNil(json["session_id"])
        XCTAssertNotNil((json["device"] as? [String: Any])?["os_version"])
    }

    func testBreadcrumbLimits() throws {
        let client = makeClient()
        for index in 0..<120 { client.addBreadcrumb(Breadcrumb(category: "log", message: "crumb \(index)")) }
        client.addBreadcrumb(Breadcrumb(category: "log", message: String(repeating: "x", count: 500)))
        let crumbs = try XCTUnwrap(client.crashContext()?.breadcrumbs)
        XCTAssertEqual(crumbs.count, 100)
        XCTAssertEqual(crumbs.first?.message, "crumb 21")
        XCTAssertEqual(crumbs.last?.message?.count, 301)
        XCTAssertNotNil(crumbs.last?.timestamp)
    }

    func testCaptureErrorUsesTypeNameAndTrimsSdkFrames() throws {
        enum CheckoutError: Error { case totalMissing }
        let client = makeClient()
        let stack = [
            "0   ApiStudio    0x0000000100000000 $s9ApiStudioAAO12captureErroryyF + 10",
            "1   Shop         0x0000000100000100 Shop.CartViewModel.checkout() -> () + 120",
            "2   UIKitCore    0x0000000100000200 -[UIApplication sendAction:to:from:forEvent:] + 96",
        ]
        client.captureError(CheckoutError.totalMissing, context: CaptureContext(tags: ["flavor": "staging"],
                                                                               extra: ["cart_id": "c1", "secret": "s"]),
                            callStack: stack)
        let event = try XCTUnwrap(client.workQueue.sync { client.errorQueue.peek(1).first })
        XCTAssertEqual(event.exceptionType, "CheckoutError")
        XCTAssertEqual(event.message, "totalMissing")
        XCTAssertEqual(event.stackTrace, stack[1...].joined(separator: "\n"))
        XCTAssertFalse(event.fatal)
        XCTAssertTrue(event.handled)
        XCTAssertEqual(event.tags, ["flavor": "staging"])
        XCTAssertEqual(event.extra, ["cart_id": "c1", "secret": .string(r)])

        let ns = ApiStudioClient.describe(NSError(domain: NSURLErrorDomain, code: -1009))
        XCTAssertEqual(ns.type, NSURLErrorDomain)
    }
}
