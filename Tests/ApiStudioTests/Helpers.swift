import Foundation
@testable import ApiStudio

/// Records every upload and answers with scripted status codes (nil = network error).
final class FakeTransport: Transport {
    struct Sent {
        let url: URL
        let headers: [String: String]
        let json: [String: Any]
    }

    private let lock = NSLock()
    private var statuses: [Int?]
    private(set) var sent: [Sent] = []
    var fallback: Int? = 202

    init(statuses: [Int?] = []) {
        self.statuses = statuses
    }

    func post(url: URL, headers: [String: String], body: Data, completion: @escaping (Int?) -> Void) {
        lock.lock()
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        sent.append(Sent(url: url, headers: headers, json: json))
        let status = statuses.isEmpty ? fallback : statuses.removeFirst()
        lock.unlock()
        DispatchQueue.global().async { completion(status) }
    }

    var batchSizes: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return sent.map { (($0.json["logs"] ?? $0.json["events"]) as? [Any])?.count ?? -1 }
    }
}

func temporaryDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("apistudio-tests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func makeClient(transport: Transport = FakeTransport(), directory: URL = temporaryDirectory(),
                defaults: UserDefaults = UserDefaults(suiteName: "apistudio-tests-\(UUID().uuidString)")!,
                now: @escaping () -> Date = Date.init,
                configure: (inout ApiStudioOptions) -> Void = { _ in }) -> ApiStudioClient {
    var options = ApiStudioOptions()
    options.storageDirectory = directory
    options.baseURL = "https://ingest.apistudio.test/"
    options.captureCrashes = false
    options.analytics = false // AnalyticsTests turn it on; other tests count only logs and errors.
    configure(&options)
    return ApiStudioClient(apiKey: "key-123", options: options, transport: transport, defaults: defaults, now: now)
}

func sampleLog(_ index: Int = 0, body: JSONValue? = ["sku": "A1"]) -> ApiLog {
    ApiLog(method: "GET", url: "https://shop.test/items/\(index)", statusCode: 200, durationMs: 5, status: "success",
           queryParams: nil, request: LogPayload(headers: nil, body: body, sizeBytes: 10),
           response: LogPayload(headers: nil, body: body, sizeBytes: 10), error: nil, isTruncated: false,
           timestamp: ISO8601.now(), sessionId: "s", device: nil, app: nil, user: nil, sdk: nil)
}
