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
    /// The on-device activity trail, when `options.activityTrail` is set.
    let trail: ActivityTrail?
    let connectivity: ConnectivityTracker?
    /// False without an API key: nothing is queued for upload or sent.
    private var uploads: Bool { !apiKey.isEmpty }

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
    let analyticsQueue: PersistentQueue<AnalyticsEvent>
    let analyticsUploader: Uploader<AnalyticsEvent>
    let analytics: AnalyticsState
    /// The anonymous analytics user: the install id, a random id kept on the device.
    let installId: String?
    private let now: () -> Date
    private var lastAnalyticsFlush = Date.distantPast // work queue only
    /// App analytics go only with an API key, and can be turned off with `options.analytics`.
    var analyticsOn: Bool { uploads && enabled && options.analytics }
    private var timer: DispatchSourceTimer?
    private var failureFlushScheduled = false
    private var contextWriteScheduled = false
    private var observers: [NSObjectProtocol] = []
    private(set) var crashReporter: CrashReporter?

    init(apiKey: String, options: ApiStudioOptions, transport: Transport = URLSessionTransport(),
         defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.apiKey = apiKey
        self.now = now
        self.analytics = AnalyticsState(now: now)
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
        self.installId = installId

        let directory = ApiStudioClient.makeDirectory(options.storageDirectory)
        self.directory = directory
        let (session, redactor, queue) = (sessionId, self.redactor, workQueue)
        let trail = (options.enabled ? options.activityTrail : nil).map {
            ActivityTrail(options: $0, sessionId: session, redactor: redactor, directory: directory, workQueue: queue)
        }
        self.trail = trail
        connectivity = trail.flatMap { $0.options.trackConnectivity ? ConnectivityTracker(trail: $0, queue: queue) : nil }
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
        analyticsQueue = PersistentQueue(fileURL: directory?.appendingPathComponent("analytics.json"),
                                         maxSize: AnalyticsLimits.maxQueue, workQueue: workQueue, onError: onError)
        analyticsUploader = Uploader(url: URL(string: "\(base)/api/v1/analytics/events") ?? fallback, apiKey: apiKey,
                                     transport: transport, queue: analyticsQueue, wrapKey: "events",
                                     batchSize: AnalyticsLimits.batch, shrink: { _ in nil },
                                     workQueue: workQueue, log: debugLog, now: now)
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
        if let trail = trail {
            var release: [String: JSONValue] = [:]
            if let app = crashContext()?.app {
                release["version"] = app.version.map(JSONValue.string)
                release["build"] = app.build.map(JSONValue.string)
            }
            trail.record("app", "App started", data: release)
            workQueue.async { trail.prune() }
        }
        #if canImport(UIKit) && !os(watchOS)
        if analyticsOn || trail.map({ $0.options.trackTaps || $0.options.trackViewControllers }) == true {
            ActivityTracking.install()
        }
        #endif
        if analyticsOn { startSession() }
        workQueue.async {
            self.connectivity?.start()
            self.logQueue.load()
            self.errorQueue.load()
            self.analyticsQueue.load()
            for event in pending { self.enqueue(event) }
            self.writeCrashContextNow()
        }
        if options.captureCrashes, let directory = directory {
            let reporter = CrashReporter(directory: directory) { [weak self] in self?.crashContext(blocking: false) }
            reporter.install()
            crashReporter = reporter
        }
        if options.captureNetwork { ApiStudioURLProtocol.register(self) }
        if uploads { startTimer() }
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
            connectivity?.stop()
            timer?.cancel()
            timer = nil
            logQueue.persistNow()
            errorQueue.persistNow()
            analyticsQueue.persistNow()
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
            self.trail?.setForeground(false)
            self.analytics.onBackground()
            self.workQueue.async {
                self.connectivity?.setForeground(false)
                self.logQueue.persistNow()
                self.errorQueue.persistNow()
                self.analyticsQueue.persistNow()
                self.writeCrashContextNow()
                self.flushOnQueue(force: true, completion: nil)
            }
        }
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil, using: save))
        // Started after the app became active: there is no notification for that any more.
        DispatchQueue.main.async { [weak self] in
            if UIApplication.shared.applicationState == .active { self?.trail?.setForeground(true) }
        }
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self = self else { return }
            self.onForeground()
            guard let trail = self.trail else { return }
            trail.setForeground(true)
            self.workQueue.async { self.connectivity?.setForeground(true) }
        })
        observers.append(center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: nil, using: save))
        #endif
    }

    // MARK: - Analytics

    /// Records one of the app's own events for the portal's Analytics page.
    func trackEvent(_ name: String, parameters: [String: Any?]? = nil) {
        guard analyticsOn, let event = analytics.event(name, anonymousId: installId, parameters: parameters) else { return }
        queueAnalytics(event)
    }

    /// Records a `screen_view`; a repeat of the screen already on top is ignored.
    func trackScreen(_ name: String, parameters: [String: Any?]? = nil) {
        guard analyticsOn, analytics.enterScreen(name) != nil,
              let event = analytics.event("screen_view", anonymousId: installId, parameters: parameters) else { return }
        queueAnalytics(event)
    }

    /// The app went to the background (the lifecycle observer calls it; tests call it directly).
    func onBackground() {
        analytics.onBackground()
    }

    /// The app came back: a new session starts after 30 minutes or more in the background.
    func onForeground() {
        if analytics.onForeground() && analyticsOn { startSession() }
    }

    private func startSession() {
        analytics.newSession()
        let release = crashContext()?.app
        var parameters: [String: Any?] = [
            "platform": "ios", "os_version": device.osVersion, "sdk": "ios", "sdk_version": ApiStudio.sdkVersion,
        ]
        if let version = release?.version { parameters["app_version"] = version }
        if let build = release?.build { parameters["app_build"] = build }
        trackEvent("session_start", parameters: parameters)
    }

    private func queueAnalytics(_ event: AnalyticsEvent) {
        workQueue.async {
            self.analyticsQueue.load() // never ahead of what the last launch left
            self.analyticsQueue.push(event)
            if self.timer != nil, self.analyticsQueue.count >= AnalyticsLimits.batch {
                self.flushAnalytics(force: false, completion: nil)
            }
        }
    }

    /// Work queue only.
    private func flushAnalytics(force: Bool, completion: (() -> Void)?) {
        guard analyticsOn else {
            completion?()
            return
        }
        lastAnalyticsFlush = now()
        analyticsUploader.flush(force: force, completion: completion)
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
        trail?.apiCall(log)
        workQueue.async {
            self.connectivity?.onApiCall(url: input.url, statusCode: statusCode, cancelled: input.cancelled, startedAt: input.startedAt)
            guard self.uploads else { return }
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
        addToTrail(crumb)
    }

    /// API calls go to the trail from `record`, after `beforeSendLog`.
    private func addToTrail(_ crumb: Breadcrumb) {
        guard let trail = trail, crumb.category != "http" else { return }
        if crumb.category == "navigation", let to = crumb.data?["to"]?.stringValue ?? crumb.message?.navigationTarget {
            trail.screen(to, timestamp: crumb.timestamp)
        } else {
            trail.record(crumb.category, crumb.message ?? crumb.category, level: crumb.level, data: crumb.data, timestamp: crumb.timestamp)
        }
    }

    func buildSupportReport(_ options: ReportOptions, completion: @escaping (Result<SupportReport, Error>) -> Void) {
        guard let trail = trail else { return completion(.failure(SupportReportError.activityTrailIsOff)) }
        let queue = DispatchQueue.global(qos: .userInitiated)
        queue.async {
            var custom: [String: JSONValue] = [:]
            if let provider = trail.options.reportContext {
                let done = DispatchSemaphore(value: 0)
                let lock = NSLock()
                var provided: [String: JSONValue]?
                queue.async {
                    let value = provider()
                    lock.lock()
                    provided = value
                    lock.unlock()
                    done.signal()
                }
                _ = done.wait(timeout: .now() + 3)
                lock.lock()
                custom = provided ?? ["report_context_error": "took longer than 3 seconds"]
                lock.unlock()
            }
            custom.merge(options.extra) { _, new in new }
            let snapshot = self.crashContext()
            self.workQueue.sync {} // an error captured just before is still on its way to the trail
            let (entries, calls, device) = self.workQueue.sync { () -> ([TrailEntry], [ApiLog], [String: JSONValue]) in
                var device: [String: JSONValue] = [:]
                if case .object(let fields)? = JSONValue.encoding(self.device) { device = fields }
                device["connection"] = self.connectivity?.connection.map(JSONValue.string)
                device["internet"] = self.connectivity?.online.map { $0 ? "working" : "not working" }
                return (trail.readEntries(), trail.readCalls(), device)
            }
            var context: [String: JSONValue] = ["session_id": .string(self.sessionId), "device": .object(device)]
            context["app"] = snapshot?.app.flatMap(JSONValue.encoding)
            context["user"] = snapshot?.user.flatMap(JSONValue.encoding)
            context["sdk"] = JSONValue.encoding(self.sdk)
            if !custom.isEmpty { context["custom"] = self.redactor.redactBody(.object(custom)) }
            completion(.success(ReportBuilder(trail: entries, calls: calls, context: context, options: options, now: Date()).build()))
        }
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
        trail?.crash(event)
        guard uploads else { return }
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
        guard uploads else {
            completion?()
            return
        }
        let analyticsDue = force || analyticsQueue.count >= AnalyticsLimits.batch
            || now().timeIntervalSince(lastAnalyticsFlush) >= AnalyticsLimits.flushInterval
        errorUploader.flush(force: force) {
            self.logUploader.flush(force: force) {
                guard analyticsDue else {
                    completion?()
                    return
                }
                self.flushAnalytics(force: force, completion: completion)
            }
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
