# Changelog

## 0.1.1 (unreleased)

- `trackException(_:fatal:)`, named like in the other adnek SDKs; `trackError`, the 0.1.0 name, stays as a
  deprecated alias and sends the same event.
- A crash older than 24 hours, sent as of the next launch, waits for the first event and takes its screen like
  `app_install`, instead of opening a visit of its own with `/` as its entry screen.
- `setDimension(_:value:)`: a custom dimension added as a prop to every later event (`nil` removes it).
- `webViewURL(_:)`: the URL with the consented visitor id (`adnek_xd`), so a web page in a `WKWebView` continues the
  visitor.
- Every event carries the network type in `app.network_type` (`wifi`, `cellular`, `ethernet`, `other`, `offline`),
  from `NWPathMonitor` (reported by adnek with its `network_type` dimension; older servers ignore it).

## 0.1.0

First release (wire protocol v1). iOS 15+, macOS 12+, Swift Package Manager, no dependencies.

- Screen views (`trackScreen`, SwiftUI `.adnekScreen`), custom events, manual goals, in-app search, outlinks,
  downloads, content impressions and interactions.
- Ecommerce: product views, cart updates, orders.
- Deep link campaigns (`trackDeepLink`), automatic `app_install` and `app_update` with the first event of a launch.
- Errors (`trackError`) with e-mail and number scrubbing; opt-in crash capture (`captureCrashes`): uncaught
  Objective-C exceptions and fatal signals, sent on the next launch.
- Cookieless by default (per-launch id in memory); consent with a persisted install id, opt-out, user id.
- Persistent offline queue (1000 events, 24 h, file protection, excluded from backups), batches of up to 50 events
  and 60 KiB, sent every 30 s, at 20 events, on reconnect and when the app goes to the background.
- Retries: `400` drops only the listed invalid events, `413` splits, `429` honours `Retry-After`, `5xx` and network
  errors back off 2 s to 5 min with jitter. Every event carries a UUID v4 `eid` kept across retries, every request
  a fresh `sent` for server-side clock correction.
- Privacy manifest (`PrivacyInfo.xcprivacy`): no tracking, no required reason APIs.
