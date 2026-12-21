# API Studio for iOS

API logs, crashes and errors from your iOS app, in the [API Studio](https://apistudio.cloud) portal.

- **Network capture**: every request made with `URLSession.shared`, plus any session (Alamofire included) whose configuration you pass to `ApiStudio.configure(_:)`. Failures are logged with status `0`.
- **Crashes**: uncaught `NSException`s and fatal signals (`SIGSEGV`, `SIGABRT`, `SIGTRAP` from Swift runtime errors, and others). They are written to disk at the moment of the crash and sent on the next launch.
- **Errors**: `ApiStudio.captureError(_:)` for errors you handle, with the call stack and the last 100 breadcrumbs.
- **Offline queue**: logs and errors wait in Application Support while the device is offline, and are sent in batches with exponential backoff.
- **On-device redaction**: secrets are replaced with `***REDACTED***` before anything leaves the phone.

The SDK never blocks or crashes your app: every internal failure is swallowed.

Requires iOS 13+ and Swift 5.9+. (Xcode 27 itself can only build for iOS 15 and later.)

## Install

### Swift Package Manager

In Xcode, choose **File → Add Package Dependencies…**, enter the repository URL, and add the `ApiStudio` library to your app target. In a `Package.swift`:

```swift
.package(url: "https://github.com/prince-saini-dev/api-studio-ios.git", from: "0.2.0"),
// …
.target(name: "Shop", dependencies: [.product(name: "ApiStudio", package: "api-studio-ios")]),
```

### CocoaPods

```ruby
pod 'ApiStudio', '~> 0.2'
```

## Set up

Start the SDK as early as possible, with the API key from the portal (**Project → Settings → API keys**). The key selects the project and environment.

```swift
import ApiStudio

// UIKit
func application(_ application: UIApplication,
                 didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    ApiStudio.start(apiKey: "<your API key>")
    return true
}

// SwiftUI
@main
struct ShopApp: App {
    init() { ApiStudio.start(apiKey: "<your API key>") }
    var body: some Scene { WindowGroup { ContentView() } }
}
```

That's enough for `URLSession.shared` traffic and crashes. The app name, version and build come from Info.plist.

### Custom sessions and Alamofire

`URLSession.shared` is captured automatically. Other sessions need API Studio in their configuration:

```swift
let session = URLSession(configuration: ApiStudio.configure(.default))

// Alamofire
let session = Session(configuration: ApiStudio.configure(URLSessionConfiguration.af.default))
```

`configure(_:)` adds the capture protocol and returns the same configuration. Calling it twice is safe. It has no effect on background sessions (`URLSessionConfiguration.background`), because iOS does not let custom protocols handle them.

### Users, breadcrumbs and errors

```swift
// After sign-in (the portal's tester filter uses this); nil on sign-out.
ApiStudio.setUser(UserInfo(id: "tester-7", email: "qa@example.com", name: "QA 7"))

// Things that happened, shown with the next error.
ApiStudio.addBreadcrumb(category: "navigation", message: "Cart → Checkout")
ApiStudio.addBreadcrumb(category: "user", message: "Tapped Pay", data: ["amount": 499])

// Errors you handle.
do {
    try checkout()
} catch {
    ApiStudio.captureError(error, context: CaptureContext(tags: ["flow": "checkout"], extra: ["cart_id": "c1"]))
}

ApiStudio.captureMessage("Payment sheet dismissed without paying")

// Send everything queued now (otherwise logs go every 10 s, at once on errors, and when the app goes to the background).
ApiStudio.flush()
```

### Problem reports from your users

With the activity trail on, the SDK keeps a timeline of screens, taps, API calls, app pauses, outages and crashes on the device, across launches. A user can send it to your support team as one PDF. This works **without an API key**: use `ApiStudio.start(options:)`.

```swift
var options = ApiStudioOptions()
var trail = ActivityTrailOptions()
trail.reportContext = { ["last_sync": .string(store.lastSync), "pending_orders": .int(Int64(store.pendingOrders))] }
options.activityTrail = trail
ApiStudio.start(apiKey: "<your API key>", options: options)

ApiStudio.reportProblem() // from a button: asks what went wrong, then opens the share sheet
```

UIKit view controllers and taps on UIKit controls are recorded automatically. In SwiftUI, call `ApiStudio.trackScreen("Cart")` from `.onAppear` and `ApiStudio.trackTap("Pay now")` in your button actions. Use `shareSupportReport(ReportOptions(note: …))` with your own form, `buildSupportReport { … }` for your own upload, and `clearActivityTrail()` on sign-out.

Off by default. While it is on, the trail and the last 50 API calls (redacted, bodies cut at 8,000 characters) are stored on the device for up to 7 days. Nothing is sent until the user shares a report. Tell your users what a report contains. What the user types is never recorded, but the visible text of a tapped control is, unless you set `recordTapText` to `false`.

When an API call gets no response, the SDK opens a connection to your API's host, `cloudflare.com` and `8.8.8.8` (no data is sent) to tell a missing internet from a server problem. Turn it off with `trackConnectivity = false`. The automatic tracking wraps `viewDidAppear` and `sendEvent`, only while `activityTrail` is set; `trackViewControllers` and `trackTaps` turn it off.

## Options

```swift
var options = ApiStudioOptions()
options.enabled = !isAppStoreBuild           // turn the SDK off without removing calls
options.app = AppInfo(version: "2.4.0", build: "118")  // override Info.plist
options.redactHeaders = ["X-Session"]        // added to the defaults
options.redactKeys = ["otp", "pin"]          // JSON keys and query parameters, added to the defaults
options.ignoreURLs = ["/health", "analytics.example.com"]
options.shouldCaptureRequest = { request in request.url?.host != "cdn.example.com" }
options.beforeSendLog = { log in log.url.contains("/internal/") ? nil : log }
options.beforeSendError = { event in event }
options.debug = true                         // print SDK diagnostics
ApiStudio.start(apiKey: "<your API key>", options: options)
```

| Option | Default | |
|---|---|---|
| `enabled` | `true` | |
| `captureNetwork` | `true` | Register for `URLSession.shared` and honour `configure(_:)` |
| `captureCrashes` | `true` | NSException and signal handlers |
| `includeDefaultRedaction` | `true` | `false` redacts only your own lists |
| `activityTrail` | `nil` | On-device timeline for problem reports |
| `analytics` | `true` | Sessions, screens and your events for the portal's Analytics page (needs an API key) |
| `maxBodyBytes` | 65,536 | Longer bodies are cut and the log is marked truncated |
| `flushInterval` | 10 s | How long logs wait to go together. 50 logs go at once; a failed call shortens it to 2 s. |
| `maxQueueSize` | 500 per queue | The oldest items are dropped while offline |
| `storageDirectory` | Application Support/ApiStudio | For example, an app group container |
| `baseURL` | hosted API Studio | |

### App analytics

With an API key, the portal's **Analytics** page shows active users, sessions, screens and your own events.
UIKit view controllers are recorded for you; in SwiftUI call `trackScreen` from `.onAppear`.

```swift
ApiStudio.trackScreen("Checkout")
ApiStudio.trackEvent("purchase", parameters: ["plan": "pro", "amount": 499])
```

`session_start` is sent on launch and when the app comes back after 30 minutes or more in the background.
A repeat of the screen already on top is ignored. Users are counted by the install id, a random id kept
on the device; do not put personal data in parameters. Names are cut at 100 characters and parameters
keep 25 keys. Events go in batches of 50 every 30 s and when the app goes to the background. Turn it off
with `options.analytics = false`.

### What is redacted

On the device, before upload, matching values become `***REDACTED***`:

- Headers: `authorization`, `cookie`, `set-cookie`, `x-api-key`, `proxy-authorization`.
- JSON keys (at any depth) and query parameters: `password`, `token`, `access_token`, `refresh_token`, `secret`, `api_key`, `authorization`, `card_number`, `cvv`.

Matching ignores case, `_` and `-`, so `accessToken` and `Access-Token` match `access_token`. Only API Studio's copy is redacted: your app still gets the real response. Bodies that aren't JSON (form posts, plain text) are not searched for keys. Binary bodies are not stored, only their size.

## How it works

- **Capture.** `ApiStudioURLProtocol` takes each HTTP(S) request, marks it, and sends it again through an internal session, passing the response back to your session. It keeps up to 64 KB of each body for the log. API Studio's own uploads go through a separate private session and are never logged.
- **Delivery.** Logs go to `POST /api/v1/logs/batch` in batches of 50, and errors to `POST /api/v1/errors/batch` in batches of 20, errors first. Retry rules follow the [protocol](../api-studio-backend/docs/sdk-protocol.md):

  | Status | Action |
  |---|---|
  | 2xx | Sent |
  | 400, 404, 410, 422 | Dropped, so one bad item never blocks the queue |
  | 413 | The batch is halved; a single item is retried once without bodies, then dropped |
  | 401, 403, 408, 429, 5xx, network error | Kept; backoff starts at 1 s, doubles, and stops at 5 min |

- **Crashes.** The `NSException` handler writes the full event as JSON. The signal handler only does async-signal-safe work: it writes the signal name, the faulting instruction (from the thread state) and `backtrace_symbols_fd` frames to a file, and runs on its own stack, so a stack overflow is still caught. The context (session, user, app version, breadcrumbs) is kept in a side file that is updated in the background. Both handlers then call the handler that was installed before them, if any, so other crash reporters keep working. On the next launch, the report is demangled, sent once, and deleted.

## Limitations

- **Symbolication.** Frames are reported as the device saw them. In a release build with symbols stripped, that means addresses and image names without function names. API Studio does not yet accept dSYM uploads, so those frames are not symbolicated. Development builds and unstripped builds show function names, and Swift symbols are demangled.
- **Swift runtime errors.** `fatalError`, force-unwrapping `nil` and out-of-range indexes are reported as `SIGTRAP` with the faulting frame, but without the message (for example "Unexpectedly found nil"). The Swift runtime prints that message only to stderr.
- **MetricKit** is not used, so hangs, watchdog kills (`0x8badf00d`), out-of-memory terminations and crashes inside app extensions or before `start` are not reported. C++ exceptions show up as `SIGABRT` without the exception type.
- **Debugger.** While Xcode's debugger is attached, it catches signals before the SDK does. To test crash reporting, run the app without the debugger.
- **Captured sessions.** The internal session follows redirects itself and uses the system's default handling for authentication challenges. Requests still succeed, but a delegate on your session won't see redirects or challenges for captured requests. **If you use certificate pinning (for example Alamofire's `ServerTrustManager`), do not call `configure(_:)` on that session, or add its hosts to `ignoreURLs`.** Per-session settings such as a custom cookie store or URL cache are not carried over to the internal session.
- **Request bodies from streams** (upload tasks) are read into memory so they can be both logged and sent.
- Uploads are not gzip-compressed. The performance endpoint is not used.

## Development

```bash
swift test                       # macOS host: all tests, including real crashes in a child process
xcodebuild test -scheme ApiStudio-Package -destination 'platform=iOS Simulator,name=iPhone 17'
pod lib lint --allow-warnings    # with LANG=en_US.UTF-8
```

Xcode 27 refuses an iOS 13 deployment target, so `pod lib lint` fails on Xcode 27 for that reason alone. Lint a copy with `deployment_target = '15.0'`, and type-check against iOS 13 with `xcrun swiftc -typecheck -target arm64-apple-ios13.0-simulator -sdk $(xcrun --sdk iphonesimulator --show-sdk-path) Sources/ApiStudio/*.swift`.

`Sources/CrashProbe` is a test helper (a small program that starts the SDK and crashes). It is not part of the library product or the pod.
