import Foundation

/// API Studio for iOS: API logs, crashes and errors, and app analytics, for the API Studio portal.
///
/// ```swift
/// ApiStudio.start(apiKey: "<key from the portal>")
/// ApiStudio.setUser(UserInfo(id: "tester-7", email: "qa@example.com"))
/// ```
///
/// Every method is safe to call from any thread, before or without `start`, and
/// never throws: SDK failures are swallowed so they never affect the app.
public enum ApiStudio {
    public static let sdkVersion = "0.2.0"
    public static let defaultBaseURL = "https://api-studio-backend-345113340482.asia-south1.run.app"

    private static let lock = NSLock()
    private static var _client: ApiStudioClient?

    static var client: ApiStudioClient? {
        lock.lock()
        defer { lock.unlock() }
        return _client
    }

    /// Starts capturing. Call once, as early as possible (e.g. in
    /// `application(_:didFinishLaunchingWithOptions:)` or your `App` initializer).
    /// Crashes from the previous launch are sent now.
    public static func start(apiKey: String, options: ApiStudioOptions = ApiStudioOptions()) {
        guard !apiKey.isEmpty || options.activityTrail != nil else {
            print("[API Studio] start needs the API key from the portal (or options.activityTrail); the SDK stays off.")
            return
        }
        let client = ApiStudioClient(apiKey: apiKey, options: options)
        lock.lock()
        let previous = _client
        _client = client
        lock.unlock()
        previous?.stop()
        client.start()
    }

    /// Starts without an API key, for problem reports only. Needs `options.activityTrail`.
    /// Nothing leaves the device until the user shares a report.
    public static func start(options: ApiStudioOptions) {
        start(apiKey: "", options: options)
    }

    /// Stops capturing and saves anything still queued for the next launch.
    public static func stop() {
        lock.lock()
        let previous = _client
        _client = nil
        lock.unlock()
        previous?.stop()
    }

    /// Adds API Studio's capture to a custom session configuration and returns it.
    /// `URLSession.shared` is covered automatically; other sessions need this.
    ///
    /// ```swift
    /// let session = URLSession(configuration: ApiStudio.configure(.default))
    /// let afSession = Alamofire.Session(configuration: ApiStudio.configure(URLSessionConfiguration.af.default))
    /// ```
    ///
    /// Background sessions do not support custom protocols, so they are not captured.
    @discardableResult
    public static func configure(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        var classes = configuration.protocolClasses ?? []
        if !classes.contains(where: { $0 == ApiStudioURLProtocol.self }) {
            classes.insert(ApiStudioURLProtocol.self, at: 0)
        }
        configuration.protocolClasses = classes
        return configuration
    }

    /// The signed-in user or tester; `nil` on sign-out.
    public static func setUser(_ user: UserInfo?) {
        client?.setUser(user)
    }

    /// Overrides the app name, version or build read from Info.plist.
    public static func setApp(_ app: AppInfo) {
        client?.setApp(app)
    }

    /// Records something that happened, shown with the next error. The last 100 are kept.
    public static func addBreadcrumb(category: String, message: String? = nil, level: String = "info",
                                     data: [String: JSONValue]? = nil) {
        client?.addBreadcrumb(Breadcrumb(category: category, message: message, level: level, data: data))
    }

    /// Reports an error the app handled, with the current call stack.
    public static func captureError(_ error: Error, context: CaptureContext = CaptureContext()) {
        guard let client = client else { return }
        client.captureError(error, context: context, callStack: Thread.callStackSymbols)
    }

    /// Reports a message as an error event (type `Message`).
    public static func captureMessage(_ message: String, context: CaptureContext = CaptureContext()) {
        guard let client = client else { return }
        client.capture(type: "Message", message: message, stack: Thread.callStackSymbols, context: context)
    }

    /// Records the screen the user is on, for the portal's Analytics page and the activity trail.
    /// UIKit view controllers are recorded for you; in SwiftUI call this from `.onAppear`. A repeat
    /// of the screen already on top is ignored by analytics.
    public static func trackScreen(_ name: String, parameters: [String: Any?]? = nil) {
        guard let client = client else { return }
        client.addBreadcrumb(Breadcrumb(category: "navigation", message: name, level: "info", data: ["to": .string(name)]))
        client.trackScreen(name, parameters: parameters)
    }

    /// Records one of your app's own events for the portal's Analytics page, e.g.
    /// `ApiStudio.trackEvent("purchase", parameters: ["plan": "pro"])`. Names are cut at 100
    /// characters; `parameters` keep 25 keys, with numbers, booleans and strings (cut at 500
    /// characters). Do not put personal data in them. Needs an API key.
    public static func trackEvent(_ name: String, parameters: [String: Any?]? = nil) {
        client?.trackEvent(name, parameters: parameters)
    }

    /// Records a tap, e.g. from a SwiftUI button. Taps on UIKit controls are recorded for you
    /// when the activity trail is on.
    public static func trackTap(_ label: String) {
        client?.addBreadcrumb(Breadcrumb(category: "tap", message: "Tapped \(label)", level: "info"))
    }

    /// Builds the problem report for your own upload. `completion` runs on a background queue.
    public static func buildSupportReport(_ options: ReportOptions = ReportOptions(),
                                          completion: @escaping (Result<SupportReport, Error>) -> Void) {
        guard let client = client, client.trail != nil else {
            completion(.failure(SupportReportError.activityTrailIsOff))
            return
        }
        client.buildSupportReport(options, completion: completion)
    }

    /// Deletes the activity trail, e.g. on sign-out.
    public static func clearActivityTrail() {
        guard let client = client, let trail = client.trail else { return }
        client.workQueue.async { trail.clear() }
    }

    /// Sends everything queued now. `completion` runs on a background queue when done
    /// (or when the server is unreachable and a retry is scheduled).
    public static func flush(completion: (() -> Void)? = nil) {
        guard let client = client else {
            completion?()
            return
        }
        client.flush(completion: completion)
    }
}
