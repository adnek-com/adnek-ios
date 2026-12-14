import Foundation

/// Settings for `Adnek.start(_:)`.
public struct AdnekConfig: Sendable {
    /// Origin of your adnek instance, e.g. `https://analytics.example.com`. Events go to `<endpoint>/api/event`.
    /// Must be HTTPS; plain HTTP is allowed in debug builds for `localhost`, `127.0.0.1` and `::1` only.
    public var endpoint: URL
    /// The app's site id in adnek.
    public var siteID: Int
    /// Host of the screen URLs (`app://<appID>/<path>`). Defaults to the bundle identifier; in an app extension, to
    /// the containing app's (the extension's id without its last component). It must be one of the app's ids (domain
    /// or allowed hosts) in adnek.
    public var appID: String?
    /// Reports crashes: uncaught Objective-C exceptions and fatal signals, sent on the next launch. See the README
    /// for what is captured and the limits.
    public var captureCrashes: Bool
    /// Logs every event and every response to the unified log (subsystem `com.adnek.sdk`).
    public var debug: Bool
    /// Logs events instead of queueing and sending them.
    public var dryRun: Bool

    public init(
        endpoint: URL, siteID: Int, appID: String? = nil, captureCrashes: Bool = false, debug: Bool = false,
        dryRun: Bool = false
    ) {
        self.endpoint = endpoint
        self.siteID = siteID
        self.appID = appID
        self.captureCrashes = captureCrashes
        self.debug = debug
        self.dryRun = dryRun
    }
}

/// A product in an ecommerce event: the viewed product, a cart line or an order line.
public struct AdnekItem: Sendable, Equatable {
    /// Product id, 1–100 characters.
    public var sku: String
    /// Product name and category, at most 200 characters each.
    public var name: String?
    public var category: String?
    /// Unit price in the site currency, 0 to 10^12.
    public var price: Double?
    /// Quantity, 1 to 1,000,000 (default 1). Ignored for product views.
    public var quantity: Int?

    public init(sku: String, name: String? = nil, category: String? = nil, price: Double? = nil, quantity: Int? = nil) {
        self.sku = sku
        self.name = name
        self.category = category
        self.price = price
        self.quantity = quantity
    }
}

/// adnek app analytics. Call `Adnek.start(_:)` once at launch; every other call does nothing before that.
///
/// Privacy by default: without `setConsent(true)` the visitor id is random per app launch and held in memory only.
/// Nothing is sent after `setOptOut(true)`. All methods are thread-safe and return at once.
public enum Adnek {
    private static let shared = Locked<Tracker?>(nil)

    static var tracker: Tracker? { shared.withLock { $0 } }

    /// Replaces the running tracker (tests).
    static func use(_ tracker: Tracker?) { shared.withLock { $0 = tracker } }

    static func with(_ body: (Tracker) -> Void) {
        guard let t = tracker else { return Log.warn("call Adnek.start(_:) before tracking") }
        body(t)
    }

    /// Starts the SDK: reads the stored state, sends what is still queued, sends the queue every 30 seconds, when
    /// 20 events are waiting, when the network comes back and when the app goes to the background. Call it once,
    /// early in the launch (`App.init` or `application(_:didFinishLaunchingWithOptions:)`); further calls are
    /// ignored. An endpoint that is not HTTPS is rejected (logged, and an assertion failure in debug builds).
    @MainActor
    public static func start(_ config: AdnekConfig) {
        guard tracker == nil else { return Log.warn("Adnek.start was called more than once; ignored") }
        #if DEBUG
        let insecureLocal = true
        #else
        let insecureLocal = false
        #endif
        guard let url = eventURL(config.endpoint, allowLocalHTTP: insecureLocal) else {
            Log.warn("endpoint must be an https:// origin (http:// only for localhost in debug builds); adnek is off")
            assertionFailure("adnek: endpoint must be an https:// origin")
            return
        }
        let context = AppContext.current(appID: config.appID)
        let storage = Storage.default(appID: context.appID.replacingOccurrences(of: "/", with: "_"))
        let t = Tracker(
            siteID: config.siteID, eventURL: url, context: context, storage: storage, debug: config.debug,
            dryRun: config.dryRun
        )
        use(t)
        // After the tracker took a crash file of the previous launch.
        if config.captureCrashes { CrashReporter.install(file: storage.crash, version: context.version, build: context.build) }
        Lifecycle.observe(t)
    }

    /// `<endpoint>/api/event`, or nil for an endpoint that is neither HTTPS nor (when allowed) local HTTP.
    static func eventURL(_ endpoint: URL, allowLocalHTTP: Bool) -> URL? {
        guard var c = URLComponents(url: endpoint, resolvingAgainstBaseURL: false), let host = c.host?.lowercased(),
              !host.isEmpty
        else { return nil }
        let scheme = c.scheme?.lowercased()
        let local = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
        guard scheme == "https" || (scheme == "http" && local && allowLocalHTTP) else { return nil }
        var path = c.path
        while path.hasSuffix("/") { path.removeLast() }
        c.path = path + "/api/event"
        c.query = nil
        c.fragment = nil
        c.user = nil
        c.password = nil
        return c.url
    }

    // MARK: Privacy

    /// Whether the user consented (a persisted install id is used).
    public static var hasConsent: Bool { tracker?.hasConsent ?? false }

    /// Whether the user opted out.
    public static var isOptedOut: Bool { tracker?.isOptedOut ?? false }

    /// `true` stores a random install id on the device and sends it with `consent: true`, so visits of later
    /// launches are linked. `false` deletes it and rewrites the stored queue at once: queued events lose the install
    /// id, the user id and the consent flag and get the per-launch id.
    public static func setConsent(_ granted: Bool) { with { $0.setConsent(granted) } }

    /// `true` stops tracking and deletes queued events; persisted until called with `false`.
    public static func setOptOut(_ optOut: Bool) { with { $0.setOptOut(optOut) } }

    /// The signed-in user's id (at most 200 characters), `nil` after sign-out. Not persisted by itself; sent only
    /// with consent, stored with queued events until they are sent; adnek stores a keyed hash of it, never the id.
    public static func setUserID(_ userID: String?) { with { $0.setUserID(userID) } }

    /// A custom dimension: every event queued after this call carries the prop `key` = `value` (at most 256
    /// characters) until it is set again, or removed with `nil`. Name the key in adnek under Settings › Custom
    /// dimensions: scope *action* reports each event's value, scope *visit* the visit's first value. `key`:
    /// `[A-Za-z0-9_.-]{1,64}`. Held in memory only; an event's own props win over a dimension with the same key, and
    /// an event carries at most 30 props.
    public static func setDimension(_ key: String, value: String?) { with { $0.setDimension(key, value: value) } }

    /// `url` for a web page in a web view (`WKWebView`), with the app's visitor id in the parameter `adnek_xd`, so
    /// the page's adnek tracker continues this visitor (the web tracker's cross-domain hand-off). Only with
    /// `setConsent(true)`: otherwise, after `setOptOut(true)`, before `start(_:)` or for a URL that is not http(s),
    /// `url` comes back without the parameter. The id is valid for 2 minutes, so call this right before loading the
    /// page; the page needs `data-cross-domain` and the visitor's consent there too.
    public static func webViewURL(_ url: URL) -> URL { tracker?.webViewURL(url) ?? url }

    // MARK: Tracking

    /// A screen view: a pageview of `app://<appID>/<path>` titled `name`. `path` defaults to `name` as a slug
    /// (`"Order History"` → `order-history`). The first screen after `trackDeepLink(_:)` carries its campaign.
    public static func trackScreen(_ name: String, path: String? = nil) { with { $0.trackScreen(name, path: path) } }

    /// A custom event: `name` 1–200 characters, an optional numeric `value` and up to 30 `props` (keys
    /// `[A-Za-z0-9_.-]{1,64}`, values as text of at most 256 characters; invalid props are dropped).
    public static func trackEvent(_ name: String, value: Double? = nil, props: [String: any CustomStringConvertible]? = nil) {
        send(Events.event(name, value: value, props: props?.mapValues { $0.description }))
    }

    /// A manual goal conversion (goal type "manual" in adnek) with optional `revenue` in the site currency.
    public static func trackGoal(_ goalID: Int, revenue: Double? = nil) { send(Events.goal(goalID, revenue: revenue)) }

    /// An in-app search; `count` = number of results (0 shows under "No results").
    public static func trackSearch(_ keyword: String, category: String? = nil, count: Int? = nil) {
        send(Events.search(keyword, category: category, count: count))
    }

    /// A link that leaves the app (absolute http(s) URL).
    public static func trackOutlink(_ url: URL) { send(Events.link("outlink", url)) }

    /// A file download (absolute http(s) URL).
    public static func trackDownload(_ url: URL) { send(Events.link("download", url)) }

    /// A content block was shown (`piece` e.g. the banner image, `target` e.g. the link).
    public static func trackContentImpression(_ name: String, piece: String? = nil, target: String? = nil) {
        send(Events.content("content_impression", name, piece: piece, target: target))
    }

    /// A content block was tapped.
    public static func trackContentInteraction(_ name: String, piece: String? = nil, target: String? = nil) {
        send(Events.content("content_interaction", name, piece: piece, target: target))
    }

    /// A product detail view.
    public static func trackProductView(_ item: AdnekItem) { send(Events.productView(item)) }

    /// The whole cart after a change (not the change), with its `total`.
    public static func trackCartUpdate(_ items: [AdnekItem], total: Double) {
        send(Events.cartUpdate(items, total: total))
    }

    /// An order, once per `id`. `revenue` is the grand total; `currency` (ISO 4217) defaults to the site currency
    /// and must match it.
    public static func trackOrder(
        id: String, revenue: Double, items: [AdnekItem] = [], subtotal: Double? = nil, tax: Double? = nil,
        shipping: Double? = nil, discount: Double? = nil, currency: String? = nil
    ) {
        send(Events.order(
            id: id, revenue: revenue, items: items, subtotal: subtotal, tax: tax, shipping: shipping,
            discount: discount, currency: currency
        ))
    }

    /// Remembers the campaign parameters (`utm_*`, `mtm_*`, `pk_*`) of the link that opened the app; the next
    /// `trackScreen` carries them, so the visit is attributed to the campaign. Other parameters are not sent.
    public static func trackDeepLink(_ url: URL) { with { $0.trackDeepLink(url) } }

    /// A handled (or, with `fatal`, unrecoverable) error: its type, its description (at most 256 characters) and the
    /// call stack of this call (Swift errors carry no stack of their own). E-mail addresses and runs of 7 or more
    /// digits are replaced before the event is queued (not offsets after `+ ` in stack frames). A fatal error is
    /// sent at once. At most 5 errors per type and minute are kept.
    public static func trackException(_ error: any Error, fatal: Bool = false) {
        let stack = Thread.callStackSymbols.drop { $0.contains("5Adnek") } // this SDK's own frames
        send(Events.error(error, fatal: fatal, stack: stack.joined(separator: "\n")))
    }

    /// The 0.1.0 name of `trackException`; sends the same event.
    @available(*, deprecated, renamed: "trackException")
    public static func trackError(_ error: any Error, fatal: Bool = false) { trackException(error, fatal: fatal) }

    /// Sends queued events now, ignoring a running backoff, and returns when done or failed.
    public static func flush() async { await tracker?.flush() }

    private static func send(_ draft: Draft?) {
        guard let draft else { return }
        with { $0.track(draft) }
    }
}

/// Validation and fields of each event type. A call that breaks a rule is logged and dropped (nil).
enum Events {
    static func event(_ name: String, value: Double?, props: [String: String]?) -> Draft? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return warn("trackEvent needs a name") }
        var d = Draft(type: "event", fields: ["name": .string(Limits.clip(n, Limits.name))])
        if let value, value.isFinite { d.fields["value"] = .double(value) }
        if let p = Limits.cleanProps(props) { d.fields["props"] = .object(p) }
        return d
    }

    static func goal(_ id: Int, revenue: Double?) -> Draft? {
        guard id > 0 else { return warn("trackGoal needs a positive goal id") }
        var d = Draft(type: "event", fields: ["name": .string("goal:\(id)")])
        if let revenue {
            guard Limits.isMoney(revenue) else { return warn("goal revenue must be 0 to 10^12") }
            d.fields["value"] = .double(revenue)
        }
        return d
    }

    static func search(_ keyword: String, category: String?, count: Int?) -> Draft? {
        let k = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return warn("trackSearch needs a keyword") }
        var props: [String: JSON] = ["search": .string(Limits.clip(k, Limits.propValue))]
        if let c = category?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty {
            props["search_cat"] = .string(Limits.clip(c, Limits.propValue))
        }
        if let count, count >= 0 { props["search_count"] = .string("\(count)") }
        return Draft(type: "search", fields: ["props": .object(props)])
    }

    static func link(_ type: String, _ url: URL) -> Draft? {
        guard Limits.isHTTPURL(url) else { return warn("\(type) needs an absolute http(s) URL of at most \(Limits.url) characters") }
        return Draft(type: type, fields: ["name": .string(url.absoluteString)])
    }

    static func content(_ type: String, _ name: String, piece: String?, target: String?) -> Draft? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, let props = Limits.cleanProps(["content_name": n, "content_piece": piece, "content_target": target])
        else { return warn("\(type) needs a name") }
        return Draft(type: type, fields: ["props": .object(props)])
    }

    static func productView(_ item: AdnekItem) -> Draft? {
        guard let it = self.item(item, view: true) else { return nil }
        return Draft(type: "product_view", fields: ["items": .array([it])])
    }

    static func cartUpdate(_ items: [AdnekItem], total: Double) -> Draft? {
        guard let its = self.items(items) else { return nil }
        guard Limits.isMoney(total) else { return warn("cart total must be 0 to 10^12") }
        return Draft(type: "cart_update", fields: ["items": .array(its), "revenue": .double(total)])
    }

    static func order(
        id: String, revenue: Double, items: [AdnekItem], subtotal: Double?, tax: Double?, shipping: Double?,
        discount: Double?, currency: String?
    ) -> Draft? {
        let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.unicodeScalars.count <= Limits.orderID else {
            return warn("order id must be 1-\(Limits.orderID) characters")
        }
        var d = Draft(type: "order", fields: ["order_id": .string(id)])
        for (key, value) in [("revenue", revenue), ("subtotal", subtotal), ("tax", tax), ("shipping", shipping), ("discount", discount)] {
            guard let value else { continue }
            guard Limits.isMoney(value) else { return warn("order \(key) must be 0 to 10^12") }
            d.fields[key] = .double(value)
        }
        if let currency {
            guard Limits.isCurrency(currency) else { return warn("currency must be an ISO 4217 code such as EUR") }
            d.fields["currency"] = .string(currency)
        }
        guard let its = self.items(items) else { return nil }
        d.fields["items"] = .array(its)
        return d
    }

    static func items(_ items: [AdnekItem]) -> [JSON]? {
        guard items.count <= Limits.items else { return warn("at most \(Limits.items) items") }
        var out: [JSON] = []
        for i in items {
            guard let it = item(i, view: false) else { return nil }
            out.append(it)
        }
        return out
    }

    static func item(_ i: AdnekItem, view: Bool) -> JSON? {
        let sku = i.sku.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sku.isEmpty, sku.unicodeScalars.count <= Limits.sku else { return warn("item sku must be 1-\(Limits.sku) characters") }
        var o: [String: JSON] = ["sku": .string(sku)]
        if let price = i.price {
            guard Limits.isMoney(price) else { return warn("item price must be 0 to 10^12") }
            o["price"] = .double(price)
        }
        if !view, let q = i.quantity {
            guard q >= 1, q <= Limits.quantity else { return warn("item quantity must be 1-\(Limits.quantity)") }
            o["quantity"] = .int(q)
        }
        if let name = i.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            o["name"] = .string(Limits.clip(name, Limits.name))
        }
        if let category = i.category?.trimmingCharacters(in: .whitespacesAndNewlines), !category.isEmpty {
            o["category"] = .string(Limits.clip(category, Limits.name))
        }
        return .object(o)
    }

    static func error(_ error: any Error, fatal: Bool, stack: String) -> Draft {
        if type(of: error) is NSError.Type, let ns = (error as Any) as? NSError {
            // Not the description: NSError's user info often holds URLs and other user data.
            return exception(type: ns.domain, message: "code \(ns.code)", stack: stack, fatal: fatal)
        }
        return exception(type: String(reflecting: type(of: error)), message: String(describing: error), stack: stack, fatal: fatal)
    }

    static func exception(type: String, message: String, stack: String, fatal: Bool) -> Draft {
        let t = Limits.clip(type.trimmingCharacters(in: .whitespacesAndNewlines), Limits.name)
        var d = Draft(type: "exception", fields: [
            "name": .string(t.isEmpty ? "Error" : t),
            "props": .object([
                // Cut before scrubbing too, so a huge text costs nothing; a replacement may lengthen it, so cut again.
                "message": .string(Limits.clip(Limits.scrub(Limits.clip(message, 4 * Limits.propValue)), Limits.propValue)),
                "fatal": .string(fatal ? "1" : "0"),
            ]),
        ])
        let s = Limits.clipBytes(Limits.scrub(Limits.clipBytes(stack, Limits.stackBytes + 512)), Limits.stackBytes)
        if !s.isEmpty { d.fields["stack"] = .string(s) }
        return d
    }

    /// The campaign parameters of a deep link as a query string, or nil without any.
    static func campaignQuery(_ url: URL) -> String? {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let campaign = items.filter { item in
            let k = item.name.lowercased()
            return k.hasPrefix("utm_") || k.hasPrefix("mtm_") || k.hasPrefix("pk_")
        }
        guard !campaign.isEmpty else { return nil }
        var c = URLComponents()
        c.queryItems = campaign
        // URLComponents leaves `+` as is, which servers read as a space.
        return c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    }

    private static func warn<T>(_ message: String) -> T? {
        Log.warn(message)
        return nil
    }
}
