import Foundation
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

/// One finished HTTP request, as the URLProtocol saw it.
struct RecordedRequest {
    var method: String
    var url: String
    var startedAt: Date
    var durationMs: Int
    var requestHeaders: [String: String]?
    var requestBody: CapturedBody = .none
    var statusCode: Int?
    var responseHeaders: [String: String]?
    var responseBody: CapturedBody = .none
    var error: String?
    var cancelled = false
}

/// The SDK's state. `ApiStudio` is a thin static facade over one of these.
final class ApiStudioClient {
    static let maxBreadcrumbs = 100
    static let maxBreadcrumbMessage = 300
    static let maxStackChars = 60_000
    static let maxMessageChars = 4_000
    static let logBatch = 50
    static let errorBatch = 20
    static let installIdKey = "apistudio.install_id"

    let options: ApiStudioOptions
    let apiKey: String
    let baseURL: String
    let sessionId = UUID().uuidString.lowercased()
    let redactor: Redactor
    let sdk = SdkInfo(name: "api_studio.ios", version: ApiStudio.sdkVersion, platform: "ios")
    let workQueue = DispatchQueue(label: "cloud.apistudio.work", qos: .utility)
    let directory: URL?

    // Context: read from any thread (including the crash handler), so behind a lock.
    private let lock = NSLock()
    private var user: UserInfo?
    private var app: AppInfo?
    private var breadcrumbs: [Breadcrumb] = []
    private let device: DeviceInfo

    // Work-queue state.
    let logQueue: PersistentQueue<ApiLog>
    let errorQueue: PersistentQueue<ErrorEvent>
    let logUploader: Uploader<ApiLog>
    let errorUploader: Uploader<ErrorEvent>
    private var timer: DispatchSourceTimer?
    private var failureFlushScheduled = false
    private var contextWriteScheduled = false
    private var observers: [NSObjectProtocol] = []
    private(set) var crashReporter: CrashReporter?

    init(apiKey: String, options: ApiStudioOptions, transport: Transport = URLSessionTransport(),
         defaults: UserDefaults = .standard) {
        self.apiKey = apiKey
        self.options = options
        var base = options.baseURL
        while base.hasSuffix("/") { base.removeLast() }
        self.baseURL = base
        self.redactor = Redactor(headers: options.redactHeaders, keys: options.redactKeys,
                                 includeDefaults: options.includeDefaultRedaction)
        self.user = options.user
        self.app = (options.app ?? AppInfo()).merged(over: AppInfo.fromMainBundle)

        var installId = defaults.string(forKey: ApiStudioClient.installIdKey)
        if installId == nil {
            installId = UUID().uuidString.lowercased()
            defaults.set(installId, forKey: ApiStudioClient.installIdKey)
        }
        self.device = Device.current(installId: installId)

        let directory = ApiStudioClient.makeDirectory(options.storageDirectory)
        self.directory = directory
        let onError: (Error) -> Void = { _ in }
        logQueue = PersistentQueue(fileURL: directory?.appendingPathComponent("logs.json"),
                                   maxSize: options.maxQueueSize, workQueue: workQueue, onError: onError)
        errorQueue = PersistentQueue(fileURL: directory?.appendingPathComponent("errors.json"),
                                     maxSize: options.maxQueueSize, workQueue: workQueue, onError: onError)
        let fallback = URL(string: ApiStudio.defaultBaseURL)!
        var debugLog: (String) -> Void = { _ in }
        if options.debug { debugLog = { print("[API Studio] \($0)") } }
        logUploader = Uploader(url: URL(string: "\(base)/api/v1/logs/batch") ?? fallback, apiKey: apiKey,
                               transport: transport, queue: logQueue, wrapKey: "logs",
                               batchSize: ApiStudioClient.logBatch, shrink: ApiStudioClient.shrinkLog,
                               workQueue: workQueue, log: debugLog)
        errorUploader = Uploader(url: URL(string: "\(base)/api/v1/errors/batch") ?? fallback, apiKey: apiKey,
                                 transport: transport, queue: errorQueue, wrapKey: "events",
                                 batchSize: ApiStudioClient.errorBatch, shrink: ApiStudioClient.shrinkError,
                                 workQueue: workQueue, log: debugLog)
    }

    var enabled: Bool { options.enabled }

    private static func makeDirectory(_ custom: URL?) -> URL? {
        let fileManager = FileManager.default
        guard let directory = custom ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ApiStudio", isDirectory: true) else { return nil }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            var url = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
            return directory
        } catch {
            return nil
        }
    }

    // MARK: - Lifecycle

    /// Hooks up capture and starts sending.
    func start() {
        guard enabled else { return }
        // Read the last launch's crash before anything overwrites its context file.
        let pending = directory.map { CrashReporter.collectPending(in: $0) } ?? []
        workQueue.async {
            self.logQueue.load()
            self.errorQueue.load()
            for event in pending { self.enqueue(event) }
            self.writeCrashContextNow()
        }
        if options.captureCrashes, let directory = directory {
            let reporter = CrashReporter(directory: directory) { [weak self] in self?.crashContext(blocking: false) }
            reporter.install()
            crashReporter = reporter
        }
        if options.captureNetwork { ApiStudioURLProtocol.register(self) }
        startTimer()
        observeLifecycle()
        flush()
    }

    func stop() {
        ApiStudioURLProtocol.unregister(self)
        crashReporter?.uninstall()
        crashReporter = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        workQueue.sync {
            timer?.cancel()
            timer = nil
            logQueue.persistNow()
            errorQueue.persistNow()
        }
    }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        let interval = max(1, options.flushInterval)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.flushOnQueue(force: false, completion: nil) }
        timer.resume()
        workQueue.async { self.timer = timer }
    }

    private func observeLifecycle() {
        #if canImport(UIKit) && !os(watchOS)
        let center = NotificationCenter.default
        let save: (Notification) -> Void = { [weak self] _ in
            guard let self = self else { return }
            self.workQueue.async {
                self.logQueue.persistNow()
                self.errorQueue.persistNow()
                self.writeCrashContextNow()
                self.flushOnQueue(force: true, completion: nil)
            }
        }
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil, using: save))
        observers.append(center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: nil, using: save))
        #endif
    }

    // MARK: - Context

    func setUser(_ user: UserInfo?) {
        lock.lock()
        self.user = user
        lock.unlock()
        scheduleCrashContextWrite()
    }

    func setApp(_ app: AppInfo) {
        lock.lock()
        self.app = app.merged(over: self.app)
        lock.unlock()
        scheduleCrashContextWrite()
    }

    /// A snapshot of the context. A crash handler passes `blocking: false`, so it never
    /// waits on a lock the crashed thread may hold.
    func crashContext(blocking: Bool = true) -> CrashContext? {
        if blocking { lock.lock() } else if !lock.try() { return nil }
        defer { lock.unlock() }
        return CrashContext(sessionId: sessionId, device: device, app: app, user: user, sdk: sdk, breadcrumbs: breadcrumbs)
    }

    /// The signal handler cannot build JSON, so the context it is reported with lives in a file.
    private func scheduleCrashContextWrite() {
        guard options.captureCrashes else { return }
        workQueue.async {
            guard !self.contextWriteScheduled else { return }
            self.contextWriteScheduled = true
            self.workQueue.asyncAfter(deadline: .now() + 0.5) { self.writeCrashContextNow() }
        }
    }

    private func writeCrashContextNow() {
        contextWriteScheduled = false
        guard options.captureCrashes, let directory = directory, let context = crashContext() else { return }
        CrashReporter.writeContext(context, in: directory)
    }

    // MARK: - Network

    /// False for API Studio's own uploads and for ignored URLs.
    func shouldCapture(_ request: URLRequest) -> Bool {
        guard enabled, options.captureNetwork, let url = request.url?.absoluteString, !url.isEmpty else { return false }
        if url.hasPrefix(baseURL) { return false }
        if options.ignoreURLs.contains(where: { !$0.isEmpty && url.contains($0) }) { return false }
        return options.shouldCaptureRequest?(request) ?? true
    }

    func record(_ input: RecordedRequest) {
        guard enabled else { return }
        let statusCode = input.statusCode ?? 0
        let failed = input.error != nil || input.cancelled || statusCode == 0 || statusCode >= 400
        let context = crashContext()
        var log = ApiLog(
            method: input.method.isEmpty ? "GET" : input.method.uppercased(),
            url: redactor.redactURL(input.url),
            statusCode: statusCode,
            durationMs: max(0, input.durationMs),
            status: input.cancelled ? "cancelled" : failed ? "error" : "success",
            queryParams: redactor.redactQuery(Redactor.parseQuery(input.url)),
            request: LogPayload(headers: redactor.redactHeaders(input.requestHeaders),
                                body: redactor.redactBody(input.requestBody.body), sizeBytes: input.requestBody.sizeBytes),
            response: LogPayload(headers: redactor.redactHeaders(input.responseHeaders),
                                 body: redactor.redactBody(input.responseBody.body), sizeBytes: input.responseBody.sizeBytes),
            error: input.error,
            isTruncated: input.requestBody.truncated || input.responseBody.truncated,
            timestamp: ISO8601.string(from: input.startedAt),
            sessionId: sessionId, device: device, app: context?.app, user: context?.user, sdk: sdk
        )
        addHttpBreadcrumb(log)
        if let beforeSend = options.beforeSendLog {
            guard let changed = beforeSend(log) else { return }
            log = changed
        }
        workQueue.async {
            self.logQueue.push(log)
            self.onLogQueued(failed: failed)
        }
    }

    /// Shorter wait once a failed call is queued: what tends to come right before a crash.
    static let failureFlushDelay: TimeInterval = 2

    /// Logs normally wait for the next timer tick and go together. A full batch goes at once,
    /// and a failed call pulls the next send in to `failureFlushDelay`. Work queue only.
    private func onLogQueued(failed: Bool) {
        guard timer != nil else { return } // not started (or stopped): nothing sends
        if logQueue.count >= ApiStudioClient.logBatch {
            logUploader.flush()
            return
        }
        guard failed, !failureFlushScheduled else { return }
        failureFlushScheduled = true
        let delay = min(ApiStudioClient.failureFlushDelay, max(1, options.flushInterval))
        workQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else { return }
            self.failureFlushScheduled = false
            guard self.timer != nil else { return }
            self.flushOnQueue(force: false, completion: nil)
        }
    }

    private func addHttpBreadcrumb(_ log: ApiLog) {
        let path = log.url.split(separator: "?", maxSplits: 1).first.map(String.init) ?? log.url
        var data: [String: JSONValue] = [
            "method": .string(log.method), "url": .string(path),
            "status_code": .int(Int64(log.statusCode)), "duration_ms": .int(Int64(log.durationMs)),
        ]
        if let error = log.error { data["error"] = .string(String(error.prefix(200))) }
        addBreadcrumb(Breadcrumb(category: "http",
                                 message: "\(log.method) \(path) \(log.statusCode == 0 ? "failed" : String(log.statusCode))",
                                 level: log.status == "success" ? "info" : "error", data: data, timestamp: log.timestamp))
    }

    // MARK: - Errors

    func addBreadcrumb(_ breadcrumb: Breadcrumb) {
        guard enabled else { return }
        var crumb = breadcrumb
        if crumb.timestamp == nil { crumb.timestamp = ISO8601.now() }
        if let message = crumb.message, message.count > ApiStudioClient.maxBreadcrumbMessage {
            crumb.message = String(message.prefix(ApiStudioClient.maxBreadcrumbMessage)) + "…"
        }
        lock.lock()
        breadcrumbs.append(crumb)
        if breadcrumbs.count > ApiStudioClient.maxBreadcrumbs {
            breadcrumbs.removeFirst(breadcrumbs.count - ApiStudioClient.maxBreadcrumbs)
        }
        lock.unlock()
        scheduleCrashContextWrite()
    }

    func captureError(_ error: Error, context: CaptureContext, callStack: [String]) {
        let (type, message) = ApiStudioClient.describe(error)
        capture(type: type, message: context.message ?? message, stack: callStack, context: context)
    }

    func capture(type: String, message: String?, stack: [String], context: CaptureContext) {
        guard enabled else { return }
        let snapshot = crashContext()
        let trace = Demangler.frames(ApiStudioClient.trimSdkFrames(stack)).joined(separator: "\n")
        let event = ErrorEvent(
            exceptionType: String(type.prefix(200)),
            message: message.map { String($0.prefix(ApiStudioClient.maxMessageChars)) },
            stackTrace: trace.isEmpty ? nil : String(trace.prefix(ApiStudioClient.maxStackChars)),
            fatal: context.fatal,
            handled: context.handled,
            timestamp: ISO8601.now(),
            fingerprint: context.fingerprint.isEmpty ? nil : context.fingerprint,
            breadcrumbs: snapshot?.breadcrumbs ?? [],
            tags: context.tags.isEmpty ? nil : context.tags,
            extra: context.extra.isEmpty ? nil : redactor.redactBody(.object(context.extra)).flatMap {
                if case .object(let fields) = $0 { return fields } else { return nil }
            },
            sessionId: sessionId, device: device, app: snapshot?.app, user: snapshot?.user, sdk: sdk
        )
        workQueue.async { self.enqueue(event) }
    }

    /// Runs `beforeSendError` and queues the event. Work queue only.
    private func enqueue(_ event: ErrorEvent) {
        var event = event
        if let beforeSend = options.beforeSendError {
            guard let changed = beforeSend(event) else { return }
            event = changed
        }
        errorQueue.push(event)
        // Send it now with the API calls that led to it. If the app dies first, both queues are
        // on disk and go on the next launch. (Crashes from the last launch are queued before the
        // timer starts, and go with the start-up flush.)
        if timer != nil { flushOnQueue(force: false, completion: nil) }
    }

    /// `DecodingError`, `Shop.CheckoutError`, or the NSError domain.
    static func describe(_ error: Error) -> (type: String, message: String) {
        let typeName = String(describing: type(of: error))
        let nsError = error as NSError
        if typeName == "NSError" || typeName.hasPrefix("__") || typeName.hasPrefix("_") {
            return (nsError.domain, "\(nsError.localizedDescription) (\(nsError.domain) \(nsError.code))")
        }
        return (typeName, String(describing: error))
    }

    /// Drops the SDK's own frames from the top of `Thread.callStackSymbols`.
    static func trimSdkFrames(_ stack: [String]) -> [String] {
        let firstOutside = stack.firstIndex { !isSdkFrame($0) } ?? 0
        return Array(stack[firstOutside...])
    }

    /// `ApiStudio` as the image (dynamic framework) or as the Swift module (static linking).
    static func isSdkFrame(_ frame: String) -> Bool {
        frame.contains(" ApiStudio ") || frame.contains("9ApiStudio") || frame.contains("ApiStudio.")
    }

    // MARK: - Delivery

    /// Sends everything queued now. Errors go first.
    func flush(completion: (() -> Void)? = nil) {
        workQueue.async { self.flushOnQueue(force: true, completion: completion) }
    }

    private func flushOnQueue(force: Bool, completion: (() -> Void)?) {
        errorUploader.flush(force: force) {
            self.logUploader.flush(force: force) { completion?() }
        }
    }

    static func shrinkLog(_ log: ApiLog) -> ApiLog? {
        if log.request?.body == nil && log.response?.body == nil { return nil }
        var smaller = log
        smaller.request?.body = nil
        smaller.response?.body = nil
        smaller.isTruncated = true
        return smaller
    }

    static func shrinkError(_ event: ErrorEvent) -> ErrorEvent? {
        let crumbs = event.breadcrumbs ?? []
        let alreadySmall = crumbs.count <= 10 && crumbs.allSatisfy { $0.data == nil }
        // Nothing left to cut: returning nil drops it, so a 413 can never loop.
        if event.extra == nil && alreadySmall { return nil }
        var smaller = event
        smaller.extra = nil
        smaller.breadcrumbs = event.breadcrumbs?.suffix(10).map { crumb in
            var crumb = crumb
            crumb.data = nil
            return crumb
        }
        return smaller
    }
}
