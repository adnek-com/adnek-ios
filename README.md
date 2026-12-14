# adnek for iOS and macOS

Privacy-first app analytics for Swift apps, for [adnek](https://adnek.com): screen views, events, goals, ecommerce,
deep link campaigns, installs and updates, errors and crash reports. Cookieless by default, no advertising id, no
IDFV, no fingerprinting, no App Tracking Transparency prompt. iOS 15+ and macOS 12+ (Mac Catalyst too), Swift
Package Manager, no dependencies.

## Install

In Xcode: **File › Add Package Dependencies…**, enter `https://github.com/adnek-com/adnek-ios` and choose the
branch `main` (there is no tagged release yet). Or in `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/adnek-com/adnek-ios", branch: "main"),
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "Adnek", package: "adnek-ios")]),
]
```

Requires Xcode 15.3 or later (Swift 5.10+; Swift 6 language mode is used where available).

In adnek, choose **Add app…** and enter your bundle id (e.g. `com.example.shop`) as the app id. If your iOS and
Android ids differ, add the second one under Settings › Privacy › Allowed hosts.

## Quick start

```swift
import Adnek
import SwiftUI

@main
struct ShopApp: App {
    init() {
        Adnek.start(AdnekConfig(endpoint: URL(string: "https://analytics.example.com")!, siteID: 7, captureCrashes: true))
    }

    var body: some Scene {
        WindowGroup { HomeView().adnekScreen("Home") }
    }
}

Adnek.trackEvent("signup", props: ["plan": "pro"]) // anywhere, from any thread
```

`endpoint` is the origin of your adnek instance (the SDK posts to `<endpoint>/api/event`) and must be HTTPS. Debug
builds may use `http://localhost`, `http://127.0.0.1` and `http://[::1]`.

Events are queued on the device and sent in batches: every 30 seconds, as soon as 20 are waiting, when the network
comes back and when the app goes to the background. All calls return at once and are safe from any thread.

## Screens

```swift
Adnek.trackScreen("Order History")                           // app://<app id>/order-history
Adnek.trackScreen("Payment", path: "checkout/payment")       // app://<app id>/checkout/payment
```

A screen view is a pageview of `app://<app id>/<path>` with the screen name as title, so all page reports, funnels
and segments work for screens. Without `path`, the name becomes the path (lower case; characters other than letters,
digits, `.`, `_` and `-` become `-`). The app id is the bundle id; set `AdnekConfig(appID:)` to use another one.

**SwiftUI:** `.adnekScreen("Cart")` on a view tracks a screen view each time the view appears.

**UIKit:** there is no automatic tracking (it would need method swizzling). Add one line to each view controller:

```swift
override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    Adnek.trackScreen("Cart")
}
```

and start the SDK in the app delegate:

```swift
func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    Adnek.start(AdnekConfig(endpoint: URL(string: "https://analytics.example.com")!, siteID: 7))
    return true
}
```

## Events, goals, search, links, content

```swift
Adnek.trackEvent("purchase_click", value: 49.9, props: ["plan": "pro", "yearly": true])
Adnek.trackGoal(3, revenue: 10)                                   // a goal of type "manual" (id from adnek)
Adnek.trackSearch("red mug", category: "Kitchen", count: 0)       // 0 results: listed under "No results"
Adnek.trackOutlink(URL(string: "https://example.org/")!)
Adnek.trackDownload(URL(string: "https://example.org/catalog.pdf")!)
Adnek.trackContentImpression("Hero banner", piece: "winter-sale.png", target: "https://example.org/sale")
Adnek.trackContentInteraction("Hero banner", piece: "winter-sale.png")
```

Event names have 1–200 characters. Props: up to 30, keys `[A-Za-z0-9_.-]{1,64}`, values become text of at most 256
characters; invalid props are dropped. Never put personal data (e-mail addresses, names) into names or props. A call
that breaks a rule (empty name, negative price, …) is dropped and logged as a warning, so it never fails a batch.

**Custom dimensions.** `Adnek.setDimension("plan", value: "pro")` adds the prop `plan=pro` to every event from then
on (screens, events, installs …), `Adnek.setDimension("plan", value: nil)` removes it. Name the key in adnek under
Settings › Custom dimensions: scope *action* reports each event's value, scope *visit* the visit's first value. Same
key rules as props; held in memory only, so set it again at each launch; an event's own props win.

## Web views

To continue the app's visitor on your website in a `WKWebView` (one visitor, not two), load the page through
`webViewURL`. It adds `adnek_xd=<install id>.<time>`, the hand-off of adnek's cross-domain linking:

```swift
webView.load(URLRequest(url: Adnek.webViewURL(URL(string: "https://shop.example.com/help")!)))
```

Only with consent (`setConsent(true)`); otherwise the URL comes back unchanged. The id is valid for 2 minutes, so
call it right before loading. The page needs the tracker with `data-cross-domain` and the visitor's consent there.

## Ecommerce

Amounts are in the site currency.

```swift
let mug = AdnekItem(sku: "MUG-01", name: "Stoneware mug", category: "Kitchen", price: 14.9)

Adnek.trackProductView(mug)
Adnek.trackCartUpdate([AdnekItem(sku: "MUG-01", price: 14.9, quantity: 2)], total: 29.8) // the whole cart
Adnek.trackOrder(id: "A-10023", revenue: 34.7, items: [AdnekItem(sku: "MUG-01", price: 14.9, quantity: 2)],
                 subtotal: 29.8, tax: 4.76, shipping: 4.9, currency: "EUR")
```

## Deep links and campaigns

Pass the link that opened the app; the next screen view carries its `utm_*`, `mtm_*` and `pk_*` parameters, so the
visit is attributed to the campaign. Other parameters are not sent.

```swift
WindowGroup { ContentView() }
    .onOpenURL { Adnek.trackDeepLink($0) }                       // SwiftUI
// UIKit: scene(_:openURLContexts:) and scene(_:continue:) → Adnek.trackDeepLink(url)
```

## Installs and updates

The first launch with the SDK sends `app_install`, the first launch of a new version `app_update` (with the previous
version). Both go out with the first event of the launch and take its screen, so an install via a deep link counts
for the link's campaign (call `trackDeepLink` before the first `trackScreen`). Adding the SDK to an app that is
already installed counts that first launch as an install. A restored backup counts as a new install (the SDK's
files are excluded from backups).

## Errors and crashes

```swift
do {
    try await checkout()
} catch {
    Adnek.trackError(error)                    // handled; trackError(error, fatal: true) for unrecoverable ones
}
```

What is sent: the error type (`MyApp.CheckoutError`; for an `NSError` its domain), the description (at most 256
characters; for an `NSError` only its code, since user info often holds URLs and user data) and the call stack of
the `trackError` call (Swift errors carry no stack of their own; it is symbolicated only in builds with symbols).
E-mail addresses and runs of 7 or more digits are replaced before the event is queued; the server scrubs again.
The other adnek SDKs call this method `trackException`; it is `trackError` here because Swift errors are `Error`
values, not exceptions. It sends the same event.

### Crash capture

`AdnekConfig(captureCrashes: true)` installs two handlers. A crashing process cannot safely send anything, so they
write a small file that the next launch sends as a fatal `exception` and deletes:

- **Uncaught Objective-C exceptions** (`NSSetUncaughtExceptionHandler`): name, reason and symbolicated call stack.
- **Fatal signals** (`SIGSEGV`, `SIGBUS`, `SIGILL`, `SIGTRAP`, `SIGABRT`, `SIGFPE`) — this includes Swift runtime
  traps such as a force-unwrapped `nil`, an index out of range or `fatalError`. The signal handler is
  async-signal-safe: it only uses memory prepared at start and `open`/`write`/`close`. It writes the signal name and
  the stack as `<frame> <image> 0x<offset>`; symbolicate an offset with the build's dSYM:
  `atos -o MyApp.app.dSYM/Contents/Resources/DWARF/MyApp -l 0x100000000 <0x100000000 + offset>`.

Limits, by design or by what an in-process reporter can do:

- Swift runtime traps arrive without their message (`Fatal error: …` goes to the console only).
- The stack is a frame-pointer walk: a crashing leaf function's caller may be missing; frames in libraries loaded
  after `start` show as `?`; frames are not symbolicated on the device (the server groups crashes by type and
  image names until symbol upload exists).
- On macOS, AppKit catches exceptions on the main thread itself (logs them, keeps running) unless the app sets
  `NSApplicationCrashOnExceptions` to `YES` in its user defaults.
- A stack overflow is reported on the main thread only (the handler needs an alternate signal stack, which is set
  up for the thread that calls `start`); on other threads it ends the process unreported.
- A crash is sent with the app version of the crashed launch. One more than 24 hours old when the app is next
  launched (older events are rejected) is sent as of that launch, with the crash time in the `crashed_at` property;
  like `app_install` it waits for the launch's first event and takes its screen.
- Out-of-memory kills, watchdog terminations and `SIGKILL` cannot be caught. A debugger catches crashes first, so
  test crash capture without Xcode attached.
- In cookieless mode the crash is sent with the next launch's visitor id (the per-launch id is never stored), so it
  counts as a separate visit: crash counts are right, the crash-free share of visits is slightly low.
- The handlers chain: the previous signal handlers and exception handler are restored or called afterwards, so other
  crash reporters keep working. Install only one signal-based reporter if you can.

## Consent and GDPR

By default the SDK is cookieless: it sends a random visitor id that lives in memory for one app launch only and is
never stored. adnek turns it into a daily hash on the server, so visitors cannot be followed across days (visitors
then count app launches per day). Nothing that identifies the user is stored on the device, so this mode usually
needs no consent banner (check with your privacy counsel).

```swift
Adnek.setConsent(true)      // user agreed: a random install id is stored and sent with `consent: true`
Adnek.setConsent(false)     // withdrawn: the install id is deleted, queued events are rewritten without it
Adnek.setOptOut(true)       // nothing is tracked or sent, the queue is deleted; persisted
Adnek.setUserID("customer-4711") // sent only with consent; adnek stores a keyed hash, never the id
```

Call `setUserID` after sign-in (and at launch when signed in) and `setUserID(nil)` after sign-out. It is not
stored by itself; with consent it is stored with queued events until they are sent (withdrawing consent removes it
from the queue). The SDK never reads the advertising id (IDFA), the vendor id (IDFV), the IP address (the server
anonymises it) or any other device identifier.

### What is stored on the device

In `Application Support/adnek/<app id>/`, excluded from backups, file protection "until first user
authentication" (readable in the background after the first unlock):

| File | Content | When |
|---|---|---|
| `queue.json` | Events not sent yet (at most 1000 and 2 MB; older than 24 h dropped); with consent their install id and user id | until sent |
| `state.json` | App version of the last launch (install/update detection), opt-out flag, install id | always; the install id only with consent |
| `crash.txt` | Type, time, app version and stack of a crash | after a crash, until the next launch |

### What is sent with every event

App version and build, platform, OS and version, device model (e.g. `iPhone15,2`), device type (mobile, tablet,
desktop, tv), logical screen size, preferred language, network type (wifi, cellular, ethernet, other or offline,
from `NWPathMonitor`), SDK version, the client time, a random event id, and a user
agent of the form `adnek-ios/0.1.0 (iOS 18.1; iPhone15,2) com.example.shop/2.4.1`.

### App Store privacy

The package ships a privacy manifest (`PrivacyInfo.xcprivacy`): no tracking, no tracking domains, no required
reason APIs (no `UserDefaults`, file timestamps, boot time or disk space), collected data types Product
Interaction, Crash Data, Search History and Device ID, all not linked and not used for tracking. If you call
`setUserID`, they are linked to the user: declare them as linked in your app's own privacy manifest.

Answers for the App Store Connect privacy questionnaire ("nutrition label"), for what the SDK sends:

| Data type | Collected when | Linked to the user | Tracking | Purpose |
|---|---|---|---|---|
| Usage Data › Product Interaction | always | No (Yes with a user id) | No | Analytics |
| Diagnostics › Crash Data | `captureCrashes` or `trackError` | No (Yes with a user id) | No | Analytics (App Functionality if you use it to fix bugs) |
| Identifiers › Device ID | only after `setConsent(true)` (random install id) | No (Yes with a user id) | No | Analytics |
| Identifiers › User ID | only if you call `setUserID` (sent with consent) | Yes | No | Analytics |
| Purchases › Purchase History | only if you use `trackOrder` / `trackCartUpdate` | No (Yes with a user id) | No | Analytics |
| Search History | only if you use `trackSearch` | No (Yes with a user id) | No | Analytics |
| Location › Coarse Location | if your adnek instance derives country/region from the anonymised IP | No | No | Analytics |

"Tracking" in Apple's sense (linking with data of other companies, data brokers, advertising) never happens, so no
App Tracking Transparency prompt is needed. Add the User ID and Purchase History entries to your app's own privacy
manifest if you use them, and mark the entries as linked if you call `setUserID`.

## Troubleshooting

- **Nothing arrives.** Start with `debug: true` and watch the Console app or Xcode's console (subsystem
  `com.adnek.sdk`): every queued event and every response is logged. `dryRun: true` logs events without sending.
- **Send now.** `await Adnek.flush()` sends the queue immediately, e.g. before a UI test assertion.
- **Warnings in the log.** Invalid calls (empty names, bad amounts, non-http links, tracking before `start`) are
  always logged as warnings.
- **`400` in the log.** The site id is wrong or the site is not an app.
- **`202` but no data.** The event was filtered on purpose: the app id (`app://<app id>/…`) is not one of the app's
  hosts in adnek (set `appID` in `AdnekConfig` if needed), or an exclusion matched.
- **An event counted twice.** Each event carries a random id (`eid`), so a retry after a timeout is stored once. In
  cookieless mode the visitor id changes at the site's midnight, so a retry that crosses it can count twice.
- **Events from a device with a wrong clock.** Each request carries the device time at sending (`sent`); adnek
  corrects the event times by the difference. Events older than 24 hours are dropped.
- **Crashes do not show up.** They are sent on the next launch, and only without a debugger attached.

## Licence

MIT, see [LICENSE](LICENSE).
