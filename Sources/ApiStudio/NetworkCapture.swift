import Foundation

/// Records HTTP(S) requests made through `URLSession`.
///
/// It is registered for `URLSession.shared` by `ApiStudio.start`, and added to custom
/// sessions (Alamofire included) with `ApiStudio.configure(_:)`. Each request it takes is
/// marked and sent again through an internal session, so it is never captured twice;
/// API Studio's own uploads go through a separate session and are skipped as well.
public final class ApiStudioURLProtocol: URLProtocol {
    static let handledKey = "cloud.apistudio.handled"

    private static let lock = NSLock()
    private static weak var _client: ApiStudioClient?
    static var client: ApiStudioClient? {
        lock.lock()
        defer { lock.unlock() }
        return _client
    }

    static func register(_ client: ApiStudioClient) {
        lock.lock()
        _client = client
        lock.unlock()
        URLProtocol.registerClass(ApiStudioURLProtocol.self)
    }

    static func unregister(_ client: ApiStudioClient) {
        lock.lock()
        let isCurrent = _client === client
        if isCurrent { _client = nil }
        lock.unlock()
        if isCurrent { URLProtocol.unregisterClass(ApiStudioURLProtocol.self) }
    }

    // MARK: URLProtocol

    public override class func canInit(with request: URLRequest) -> Bool {
        guard let scheme = request.url?.scheme?.lowercased(), scheme == "http" || scheme == "https",
              URLProtocol.property(forKey: handledKey, in: request) == nil,
              let client = client else { return false }
        return client.shouldCapture(request)
    }

    public override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    private var forwardedTask: URLSessionDataTask?
    private var clientRunLoop: CFRunLoop?
    private var startedAt = Date()
    private var requestBody: Data?
    private var response: URLResponse?
    private var responseData = Data()
    private var responseSize = 0
    private var maxBodyBytes = 64 * 1024
    private var stopped = false
    private let stateLock = NSLock()

    public override func startLoading() {
        clientRunLoop = CFRunLoopGetCurrent()
        startedAt = Date()
        maxBodyBytes = ApiStudioURLProtocol.client?.options.maxBodyBytes ?? maxBodyBytes
        let mutable = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        URLProtocol.setProperty(true, forKey: ApiStudioURLProtocol.handledKey, in: mutable)
        if mutable.httpBody == nil, let stream = mutable.httpBodyStream {
            // Upload tasks hand the body over as a stream; read it so it can be both logged and sent.
            let data = ApiStudioURLProtocol.read(stream)
            mutable.httpBodyStream = nil
            mutable.httpBody = data
        }
        requestBody = mutable.httpBody
        forwardedTask = Forwarder.shared.start(mutable as URLRequest, for: self)
    }

    public override func stopLoading() {
        stateLock.lock()
        stopped = true
        stateLock.unlock()
        forwardedTask?.cancel()
    }

    private static func read(_ stream: InputStream) -> Data {
        var data = Data()
        stream.open()
        defer { stream.close() }
        let size = 16 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: size)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    /// URLProtocol clients must be called on the thread that called `startLoading`.
    private func onClientThread(_ block: @escaping () -> Void) {
        guard let runLoop = clientRunLoop else { return block() }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, block)
        CFRunLoopWakeUp(runLoop)
    }

    private var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    // MARK: Forwarded task events (on the forwarder's delegate queue)

    fileprivate func forwardedDidReceive(_ response: URLResponse) {
        self.response = response
        onClientThread {
            guard !self.isStopped else { return }
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
    }

    fileprivate func forwardedDidReceive(_ data: Data) {
        responseSize += data.count
        if responseData.count <= maxBodyBytes {
            responseData.append(data.prefix(maxBodyBytes + 1 - responseData.count))
        }
        onClientThread {
            guard !self.isStopped else { return }
            self.client?.urlProtocol(self, didLoad: data)
        }
    }

    fileprivate func forwardedDidComplete(_ error: Error?) {
        let stoppedEarly = isStopped
        onClientThread {
            guard !self.isStopped else { return }
            if let error = error { self.client?.urlProtocol(self, didFailWithError: error) }
            else { self.client?.urlProtocolDidFinishLoading(self) }
        }
        record(error: error, cancelled: stoppedEarly)
    }

    private func record(error: Error?, cancelled stoppedEarly: Bool) {
        guard let client = ApiStudioURLProtocol.client else { return }
        let http = response as? HTTPURLResponse
        let nsError = error as NSError?
        let cancelled = stoppedEarly || (nsError?.domain == NSURLErrorDomain && nsError?.code == NSURLErrorCancelled)
        let requestHeaders = request.allHTTPHeaderFields
        let responseHeaders = http.map(ApiStudioURLProtocol.stringHeaders)
        var recorded = RecordedRequest(
            method: request.httpMethod ?? "GET",
            url: request.url?.absoluteString ?? "",
            startedAt: startedAt,
            durationMs: Int(Date().timeIntervalSince(startedAt) * 1000)
        )
        recorded.requestHeaders = requestHeaders
        recorded.requestBody = BodyCapture.capture(requestBody, contentType: ApiStudioURLProtocol.header("Content-Type", in: requestHeaders),
                                                   maxBytes: maxBodyBytes)
        recorded.statusCode = http?.statusCode
        recorded.responseHeaders = responseHeaders
        if response != nil {
            recorded.responseBody = BodyCapture.capture(responseData, totalSize: responseSize,
                                                        contentType: ApiStudioURLProtocol.header("Content-Type", in: responseHeaders),
                                                        maxBytes: maxBodyBytes)
        }
        if let nsError = nsError {
            recorded.error = "\(nsError.domain) \(nsError.code): \(nsError.localizedDescription)"
        }
        recorded.cancelled = cancelled
        client.record(recorded)
    }

    private static func stringHeaders(_ response: HTTPURLResponse) -> [String: String] {
        var headers: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            headers[String(describing: key)] = String(describing: value)
        }
        return headers
    }

    private static func header(_ name: String, in headers: [String: String]?) -> String? {
        headers?.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// One internal session that sends the requests `ApiStudioURLProtocol` takes over.
/// It follows redirects itself and uses the system's default handling for auth challenges.
final class Forwarder: NSObject, URLSessionDataDelegate {
    private static let lock = NSLock()
    private static var _shared: Forwarder?

    /// Tests replace this to send forwarded requests to a stub protocol.
    static var configuration: URLSessionConfiguration = .default {
        didSet {
            lock.lock()
            _shared?.session.finishTasksAndInvalidate()
            _shared = nil
            lock.unlock()
        }
    }

    static var shared: Forwarder {
        lock.lock()
        defer { lock.unlock() }
        if let shared = _shared { return shared }
        let created = Forwarder(configuration: configuration)
        _shared = created
        return created
    }

    private var session: URLSession!
    private var protocols: [Int: ApiStudioURLProtocol] = [:]
    private let tasksLock = NSLock()

    private init(configuration: URLSessionConfiguration) {
        super.init()
        let queue = OperationQueue()
        queue.name = "cloud.apistudio.forwarder"
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func start(_ request: URLRequest, for owner: ApiStudioURLProtocol) -> URLSessionDataTask {
        let task = session.dataTask(with: request)
        tasksLock.lock()
        protocols[task.taskIdentifier] = owner
        tasksLock.unlock()
        task.resume()
        return task
    }

    private func owner(of task: URLSessionTask, remove: Bool = false) -> ApiStudioURLProtocol? {
        tasksLock.lock()
        defer { tasksLock.unlock() }
        return remove ? protocols.removeValue(forKey: task.taskIdentifier) : protocols[task.taskIdentifier]
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        owner(of: dataTask)?.forwardedDidReceive(response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        owner(of: dataTask)?.forwardedDidReceive(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        owner(of: task, remove: true)?.forwardedDidComplete(error)
    }
}
