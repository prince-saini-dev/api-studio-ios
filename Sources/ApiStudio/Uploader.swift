import Foundation

enum UploadOutcome: Equatable {
    case accepted, dropped, tooLarge, retryLater
}

/// Retry rules from the protocol: drop what can never succeed, keep the rest.
/// `nil` is a network error (offline, DNS, timeout).
func classify(_ status: Int?) -> UploadOutcome {
    guard let status = status else { return .retryLater }
    if (200..<300).contains(status) { return .accepted }
    if status == 413 { return .tooLarge }
    if [400, 404, 410, 422].contains(status) { return .dropped }
    return .retryLater // 401/403, 408, 429, 5xx, anything else
}

/// Sends a POST and reports the status code, or nil for a network error.
protocol Transport {
    func post(url: URL, headers: [String: String], body: Data, completion: @escaping (Int?) -> Void)
}

/// Uploads go through a private ephemeral session that has no custom protocols,
/// so they are never captured as logs.
final class URLSessionTransport: Transport {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    func post(url: URL, headers: [String: String], body: Data, completion: @escaping (Int?) -> Void) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        // Each header once (the protocol requires it).
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let mutable = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        URLProtocol.setProperty(true, forKey: ApiStudioURLProtocol.handledKey, in: mutable)
        session.dataTask(with: mutable as URLRequest) { _, response, error in
            if error != nil { return completion(nil) }
            completion((response as? HTTPURLResponse)?.statusCode)
        }.resume()
    }
}

private struct BatchKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// `{"<key>": [items]}`, e.g. `{"logs": [...]}`.
private struct Batch<T: Encodable>: Encodable {
    let key: String
    let items: [T]

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: BatchKey.self)
        try container.encode(items, forKey: BatchKey(stringValue: key))
    }
}

/// Sends one queue in batches, one request at a time, with exponential backoff
/// (1 s doubling, at most 5 min). Every method must be called on `workQueue`.
final class Uploader<T: Codable> {
    static var minBackoff: TimeInterval { 1 }
    static var maxBackoff: TimeInterval { 5 * 60 }

    private let url: URL
    private let apiKey: String
    private let transport: Transport
    private let queue: PersistentQueue<T>
    private let wrapKey: String
    private let defaultBatchSize: Int
    private let shrink: (T) -> T?
    private let workQueue: DispatchQueue
    private let log: (String) -> Void
    private let now: () -> Date

    private(set) var batchSize: Int
    private(set) var failures = 0
    private(set) var retryAt: Date?
    private var sending = false
    /// Items still to send in this flush: what was queued when it started.
    private var remaining = 0
    private var waiting: [() -> Void] = []

    init(url: URL, apiKey: String, transport: Transport, queue: PersistentQueue<T>, wrapKey: String, batchSize: Int,
         shrink: @escaping (T) -> T?, workQueue: DispatchQueue, log: @escaping (String) -> Void = { _ in },
         now: @escaping () -> Date = Date.init) {
        self.url = url
        self.apiKey = apiKey
        self.transport = transport
        self.queue = queue
        self.wrapKey = wrapKey
        self.defaultBatchSize = batchSize
        self.batchSize = batchSize
        self.shrink = shrink
        self.workQueue = workQueue
        self.log = log
        self.now = now
    }

    /// Sends what is queued when the flush starts; items queued meanwhile wait for the next
    /// flush, so a busy app never turns one flush into a stream of tiny requests. Calls
    /// `completion` (on the work queue) when done or a retry is pending. `force` ignores the backoff.
    func flush(force: Bool = false, completion: (() -> Void)? = nil) {
        if !force, let retryAt = retryAt, now() < retryAt {
            completion?()
            return
        }
        if let completion = completion { waiting.append(completion) }
        guard !sending else { return }
        sending = true
        queue.load()
        remaining = queue.count
        sendNext()
    }

    private func finish() {
        sending = false
        let callbacks = waiting
        waiting = []
        callbacks.forEach { $0() }
    }

    private func sendNext() {
        guard remaining > 0 else { return finish() }
        let batch = queue.peek(min(batchSize, remaining))
        guard !batch.isEmpty else { return finish() }
        let body: Data
        do {
            body = try JSONEncoder().encode(Batch(key: wrapKey, items: batch))
        } catch {
            log("Dropped \(batch.count) item(s) that could not be encoded.")
            queue.drop(batch.count)
            remaining -= batch.count
            return sendNext()
        }
        let headers = ["Content-Type": "application/json", "Authorization": "Bearer \(apiKey)"]
        transport.post(url: url, headers: headers, body: body) { [weak self] status in
            guard let self = self else { return }
            self.workQueue.async { self.handle(classify(status), batch: batch) }
        }
    }

    private func handle(_ outcome: UploadOutcome, batch: [T]) {
        switch outcome {
        case .accepted, .dropped:
            if outcome == .dropped { log("Dropped \(batch.count) rejected item(s).") }
            queue.drop(batch.count)
            remaining -= batch.count
            failures = 0
            retryAt = nil
            batchSize = defaultBatchSize
        case .tooLarge:
            if batch.count > 1 {
                batchSize = max(1, batch.count / 2)
            } else if let first = batch.first, let smaller = shrink(first) {
                // shrink() returns nil for an item it already shrank, so this ends.
                queue.replaceFirst(smaller)
                log("Retrying an oversized item without bodies.")
            } else {
                queue.drop(1)
                remaining -= 1
            }
        case .retryLater:
            failures += 1
            let delay = min(Uploader.maxBackoff, Uploader.minBackoff * pow(2, Double(min(failures - 1, 16))))
            retryAt = now().addingTimeInterval(delay)
            log("Upload paused; retrying in \(Int(delay)) s.")
            return finish()
        }
        sendNext()
    }
}
