# Changelog

## Unreleased

### Added
- **App analytics for the portal's Analytics page.** With an API key, the SDK sends `session_start` (on launch, and after 30 minutes or more in the background), a `screen_view` for every UIKit view controller, and your own events from the new `ApiStudio.trackEvent(_:parameters:)`. `ApiStudio.trackScreen(_:)` now also feeds analytics (use it in SwiftUI). Users are counted by the install id. Events go in batches every 30 s and when the app goes to the background. Turn it off with `options.analytics = false`.

## 0.2.0

### Added
- **Problem reports from your users**, with or without an API key. `options.activityTrail` keeps an on-device timeline of screens, taps, API calls, app pauses, outages and crashes across launches. Off by default.
- `ApiStudio.reportProblem()` asks what went wrong and shares one PDF. `shareSupportReport`, `buildSupportReport`, `clearActivityTrail`, `trackScreen` and `trackTap` cover the rest.
- `ApiStudio.start(options:)` without an API key, for problem reports only.

### Improved
- Logs are sent together every 10 s (50 at once, 2 s after a failed call). Errors go at once, with the calls that led to them, and everything queued is sent when the app goes to the background.

## 0.1.0

- First release.
