# Changelog

## 0.2.0

### Added
- **Problem reports from your users**, with or without an API key. `options.activityTrail` keeps an on-device timeline of screens, taps, API calls, app pauses, outages and crashes across launches. Off by default.
- `ApiStudio.reportProblem()` asks what went wrong and shares one PDF. `shareSupportReport`, `buildSupportReport`, `clearActivityTrail`, `trackScreen` and `trackTap` cover the rest.
- `ApiStudio.start(options:)` without an API key, for problem reports only.

### Improved
- Logs are sent together every 10 s (50 at once, 2 s after a failed call). Errors go at once, with the calls that led to them, and everything queued is sent when the app goes to the background.

## 0.1.0

- First release.
