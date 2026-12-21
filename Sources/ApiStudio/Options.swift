import Foundation

/// Settings for `ApiStudio.start(apiKey:options:)`. Every field has a sensible default.
public struct ApiStudioOptions {
    /// Defaults to the hosted API Studio backend.
    public var baseURL: String = ApiStudio.defaultBaseURL
    /// Turn the SDK off (e.g. in App Store builds) without removing calls.
    public var enabled = true
    /// Record requests made with `URLSession.shared` and sessions passed to `ApiStudio.configure(_:)`.
    public var captureNetwork = true
    /// Report uncaught NSExceptions and fatal signals (sent on the next launch).
    public var captureCrashes = true
    /// Defaults to name, version and build from Info.plist.
    public var app: AppInfo?
    public var user: UserInfo?
    /// Extra header names to redact (added to the defaults).
    public var redactHeaders: [String] = []
    /// Extra JSON body keys / query parameters to redact (added to the defaults).
    public var redactKeys: [String] = []
    /// Set false to redact only your own lists.
    public var includeDefaultRedaction = true
    /// Requests whose URL contains any of these strings are never logged.
    public var ignoreURLs: [String] = []
    /// Return false to skip a request.
    public var shouldCaptureRequest: ((URLRequest) -> Bool)?
    /// Body bytes kept per request/response; longer bodies are cut and marked truncated.
    public var maxBodyBytes = 64 * 1024
    /// How long logs wait to be sent together. Default 10 s. A full batch (50 logs) goes at
    /// once, a failed call shortens the wait to 2 s, and errors are sent immediately with the
    /// logs that led to them. Everything queued is also sent when the app goes to the background.
    public var flushInterval: TimeInterval = 10
    /// App analytics for the portal's Analytics page: sessions, screen views (UIKit view
    /// controllers automatically, SwiftUI with `ApiStudio.trackScreen`) and your own events from
    /// `ApiStudio.trackEvent`. On whenever an API key is set; users are counted by a random install
    /// id kept on the device. Set false to send none.
    public var analytics = true
    /// Items kept per queue while offline; the oldest are dropped.
    public var maxQueueSize = 500
    /// Where the offline queue and crash reports live. Defaults to Application Support/ApiStudio.
    public var storageDirectory: URL?
    /// Set this to keep an on-device trail of screens, taps, API calls, outages and crashes for
    /// `ApiStudio.reportProblem()`. Off (nil) by default. Works without an API key. It also stores
    /// the last 50 API calls (redacted) on the device.
    public var activityTrail: ActivityTrailOptions?
    /// Change or drop (return nil) a log before it is queued.
    public var beforeSendLog: ((ApiLog) -> ApiLog?)?
    /// Change or drop (return nil) an error before it is queued.
    public var beforeSendError: ((ErrorEvent) -> ErrorEvent?)?
    /// Print SDK diagnostics.
    public var debug = false

    public init() {}
}
