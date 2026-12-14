import Foundation

/// An event before the common fields are added: its type and its own fields.
struct Draft: Sendable, Equatable {
    let type: String
    var fields: [String: JSON] = [:]
}

/// The SDK's state and event pipeline: consent and ids, install and update detection, screens and campaigns, and
/// queueing. Thread-safe; lock order is tracker → store (the store never calls back).
final class Tracker: @unchecked Sendable {
    /// Queued events are sent at least this often, and as soon as `flushAt` are queued.
    static let flushInterval: Double = 30
    static let flushAt = 20
    /// Exceptions kept per error type and minute (a loop that throws must not flood the queue).
    static let maxExceptionsPerMinute = 5
    /// A screen tracked again within this time (ms) by `.adnekScreen` is the same view appearing again.
    static let screenDedupe: Int64 = 1000

    struct Launch {
        let type: String
        let fields: [String: JSON]
        let ts: Int64
    }

    enum Choice { case consent(Bool), optOut(Bool) }

    struct State {
        var persisted = PersistedState()
        /// False while the state file exists but cannot be read (protected data before the first unlock): nothing
        /// is queued or sent, and consent or opt-out set meanwhile is applied once it is read.
        var ready = false
        var pending: [Choice] = []
        var userID: String?
        /// Props added to every event (`Adnek.setDimension`).
        var dimensions: [String: String] = [:]
        var screenURL: String
        /// Query of the last deep link, for the next screen view.
        var campaign: String?
        /// app_install / app_update of this launch, waiting for the first event (see `releaseLaunch`).
        var launch: Launch?
        /// A crash of an earlier launch too old for the collector, sent as of this launch: like `launch`, it waits
        /// for the first event. `version`: app version and build of the crashed launch.
        var staleCrash: (draft: Draft, version: (String, String)?)?
        var lastScreen: (url: String, ts: Int64)?
        var exceptions: (minute: Int64, counts: [String: Int]) = (0, [:])
    }

    let siteID: Int
    let context: AppContext
    let store: EventStore
    let dispatcher: Dispatcher
    let storage: Storage
    let launchVID: String
    let dryRun: Bool
    private let launchTS: Int64
    private let log: Log
    private let now: @Sendable () -> Date
    private let state: Locked<State>
    /// The connection now (`wifi`, `cellular`, `ethernet`, `other`, `offline`), "" until known; set by `Lifecycle`.
    let networkType = Locked("")

    init(
        siteID: Int, eventURL: URL, context: AppContext, storage: Storage, transport: Transport = URLSessionTransport(),
        debug: Bool = false, dryRun: Bool = false,
        now: @escaping @Sendable () -> Date = Date.init,
        random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
        autoRetry: Bool = true
    ) {
        self.siteID = siteID
        self.context = context
        self.storage = storage
        self.dryRun = dryRun
        self.now = now
        log = Log(enabled: debug || dryRun)
        launchVID = Limits.randomHex()
        launchTS = ms(now())
        storage.prepare()

        let state = Locked(State(screenURL: "app://\(context.appID)/"))
        self.state = state
        store = EventStore(file: storage.queue)
        dispatcher = Dispatcher(
            store: store, transport: transport, url: eventURL,
            headers: ["Content-Type": "application/json", "User-Agent": context.userAgent],
            consentNow: { state.withLock { $0.persisted.installID != nil } }, launchVID: launchVID,
            now: now, random: random, log: log, autoRetry: autoRetry
        )
        _ = state.withLock { load(&$0) }
    }

    /// Retries reading the state file if it could not be read at launch (protected data became available).
    func retryLoad() {
        _ = state.withLock { load(&$0) }
    }

    /// Reads the persisted state and handles what the last launch left: a crash, an install or an update. Does
    /// nothing while the state file cannot be read; true once it was read.
    @discardableResult
    private func load(_ st: inout State) -> Bool {
        if st.ready { return true }
        switch Storage.read(storage.state) {
        case .unreadable: return false
        case .missing: break
        case .data(let data): st.persisted = (try? JSONDecoder().decode(PersistedState.self, from: data)) ?? PersistedState()
        }
        st.ready = true
        let pending = st.pending
        st.pending = []
        for choice in pending { apply(choice, &st) }

        // A crash of an earlier launch: queued as it is, it belongs to that launch, not to this launch's visit.
        let crash = CrashReport.take(from: storage.crash)
        if st.persisted.optOut {
            store.clear()
        } else if let crash {
            var draft = Events.exception(type: crash.type, message: crash.message, stack: crash.stack, fatal: true)
            let version = crash.version.isEmpty ? nil : (crash.version, crash.build)
            if crash.ts < launchTS - EventStore.maxAge, case .object(var props)? = draft.fields["props"] {
                // Too old for the collector: sent as of this launch, with the time of the crash, once the first
                // event gives it a screen (not a visit of its own at `app://<app id>/`).
                // ponytail: held in memory only; lost if this launch crashes again before any event or send.
                props["crashed_at"] = .string(ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(crash.ts) / 1000)))
                draft.fields["props"] = .object(props)
                st.staleCrash = (draft, version)
            } else {
                enqueue([event(draft, ts: crash.ts, st: &st, version: version)])
            }
        }
        switch st.persisted.version {
        case nil:
            st.launch = Launch(type: "app_install", fields: [:], ts: launchTS)
        case let prev? where prev != context.version:
            st.launch = Launch(
                type: "app_update", fields: ["props": .object(["prev_version": .string(Limits.clip(prev, Limits.propValue))])],
                ts: launchTS
            )
        default: break
        }
        // The new version is stored once its install or update event is queued (`releaseLaunch`).
        var changed = !pending.isEmpty
        if st.persisted.optOut { st.launch = nil }
        if st.launch == nil && st.persisted.version != context.version {
            st.persisted.version = context.version
            changed = true
        }
        if changed { save(st) }
        return true
    }

    // MARK: Privacy

    var hasConsent: Bool { state.withLock { $0.persisted.installID != nil } }
    var isOptedOut: Bool { state.withLock { $0.persisted.optOut } }
    /// The visitor id sent now: the install id with consent, else the per-launch id.
    var visitorID: String { state.withLock { $0.persisted.installID ?? launchVID } }

    func setConsent(_ granted: Bool) { change(.consent(granted)) }

    func setOptOut(_ optOut: Bool) { change(.optOut(optOut)) }

    private func change(_ choice: Choice) {
        state.withLock { st in
            guard load(&st) else { return st.pending.append(choice) }
            apply(choice, &st)
            save(st)
        }
    }

    private func apply(_ choice: Choice, _ st: inout State) {
        switch choice {
        case .consent(true):
            if st.persisted.installID == nil { st.persisted.installID = Limits.randomHex() }
        case .consent(false):
            st.persisted.installID = nil
            // Queued events lose the install id, the user id and the consent flag, also in the stored queue.
            let vid = launchVID
            store.rewrite { $0.withoutConsent(launchVID: vid) }
        case .optOut(let optOut):
            st.persisted.optOut = optOut
            if optOut {
                if st.launch != nil { st.persisted.version = context.version }
                st.launch = nil
                st.staleCrash = nil
                store.clear()
            }
        }
    }

    func setUserID(_ id: String?) {
        let id = id?.trimmingCharacters(in: .whitespacesAndNewlines)
        state.withLock { $0.userID = id == nil || id!.isEmpty ? nil : Limits.clip(id!, Limits.userID) }
    }

    func setDimension(_ key: String, value: String?) {
        guard Limits.isPropKey(key) else { return Log.warn("setDimension needs a key of 1-64 letters, digits, _ . or -") }
        let v = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        state.withLock { $0.dimensions[key] = v == nil || v!.isEmpty ? nil : Limits.clip(v!, Limits.propValue) }
    }

    /// `url` with the install id as `adnek_xd` (consent only, see `Adnek.webViewURL`).
    func webViewURL(_ url: URL) -> URL {
        let id = state.withLock { $0.ready && !$0.persisted.optOut ? $0.persisted.installID : nil }
        return Limits.crossDomainURL(url, vid: id, now: now())
    }

    // MARK: Tracking

    /// `dedupe`: ignore the same screen again within `screenDedupe` (a SwiftUI view's repeated `onAppear`).
    func trackScreen(_ name: String, path: String? = nil, dedupe: Bool = false) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let slug = Limits.slugPath(path ?? name)
        if title.isEmpty && slug.isEmpty { return Log.warn("trackScreen needs a name") }
        let ts = ms(now())
        state.withLock { st in
            let screen = Limits.clipBytes("app://\(context.appID)/\(slug)", Limits.url)
            if dedupe, let last = st.lastScreen, last.url == screen, ts - last.ts < Self.screenDedupe { return }
            st.lastScreen = (screen, ts)
            st.screenURL = screen
            let query = st.campaign
            st.campaign = nil
            var url = screen
            if let query, url.utf8.count + query.utf8.count + 1 <= Limits.url { url += "?" + query }
            var draft = Draft(type: "pageview", fields: ["url": .string(url)])
            if !title.isEmpty { draft.fields["title"] = .string(Limits.clip(title, Limits.title)) }
            emit(draft, ts: ts, st: &st)
        }
    }

    /// Remembers the campaign parameters of a deep link for the next screen view.
    func trackDeepLink(_ url: URL) {
        guard let query = Events.campaignQuery(url) else { return }
        state.withLock { $0.campaign = query }
    }

    func track(_ draft: Draft) {
        let ts = ms(now())
        state.withLock { emit(draft, ts: ts, st: &$0) }
    }

    /// Releases a waiting install or update event (timer, background, flush).
    func releaseLaunch() {
        state.withLock { st in
            guard load(&st) else { return }
            releaseLaunch(url: nil, st: &st)
        }
    }

    /// Sends queued events now, ignoring a running backoff.
    func flush() async {
        releaseLaunch()
        if !dryRun { await dispatcher.flush(force: true) }
    }

    /// Periodic send: respects a running backoff.
    func tick() {
        releaseLaunch()
        if !dryRun { Task { await dispatcher.flush() } }
    }

    // MARK: Internals

    private func emit(_ draft: Draft, ts: Int64, st: inout State) {
        guard load(&st), !st.persisted.optOut else { return }
        if draft.type == "exception", case .string(let name)? = draft.fields["name"] {
            if st.exceptions.minute != ts / 60_000 { st.exceptions = (ts / 60_000, [:]) }
            let n = (st.exceptions.counts[name] ?? 0) + 1
            st.exceptions.counts[name] = n
            if n > Self.maxExceptionsPerMinute { return log.debug("dropped a \(name): more than \(Self.maxExceptionsPerMinute) this minute") }
        }
        releaseLaunch(url: draft.fields["url"] ?? .string(st.screenURL), st: &st)
        enqueue([event(draft, ts: ts, st: &st)])
        // A fatal error is sent at once: the app may not live much longer.
        if case .object(let props)? = draft.fields["props"], draft.type == "exception", props["fatal"] == .string("1"), !dryRun {
            Task { await dispatcher.flush(force: true) }
        }
    }

    /// Queues app_install / app_update of this launch, then stores the new version. It waits for the first event and
    /// takes its URL (with a deep link's campaign), so the install shares the visit, entry screen and campaign of the
    /// first screen instead of opening a visit of its own at `app://<app id>/`. Without an event it goes out with the
    /// next send. A stale crash (`staleCrash`) is held and released the same way.
    private func releaseLaunch(url: JSON?, st: inout State) {
        guard !st.persisted.optOut else { return }
        if let l = st.launch {
            st.launch = nil
            var draft = Draft(type: l.type, fields: l.fields)
            if let url { draft.fields["url"] = url }
            enqueue([event(draft, ts: l.ts, st: &st)])
            store.persistNow()
            st.persisted.version = context.version
            save(st)
        }
        if var crash = st.staleCrash {
            st.staleCrash = nil
            if let url { crash.draft.fields["url"] = url }
            enqueue([event(crash.draft, ts: launchTS, st: &st, version: crash.version)])
        }
    }

    /// `version`: app version and build of an earlier launch (a crash), instead of this launch's.
    private func event(_ draft: Draft, ts: Int64, st: inout State, version: (String, String)? = nil) -> QueuedEvent {
        var body = draft.fields
        body["site"] = .int(siteID)
        body["type"] = .string(draft.type)
        if body["url"] == nil { body["url"] = .string(st.screenURL) }
        if !st.dimensions.isEmpty {
            var props: [String: JSON] = [:]
            if case .object(let own)? = body["props"] { props = own } // an event's own props win
            for key in st.dimensions.keys.sorted() where props.count < Limits.props && props[key] == nil {
                props[key] = .string(st.dimensions[key]!)
            }
            body["props"] = .object(props)
        }
        body["ts"] = .int(Int(ts))
        var app = context
        if let (v, b) = version { (app.version, app.build) = (v, b) }
        var appFields = app.app
        let network = networkType.withLock { $0 }
        if !network.isEmpty { appFields["network_type"] = .string(network) }
        body["app"] = .object(appFields)
        if !context.screen.isEmpty { body["screen"] = .string(context.screen) }
        if !context.lang.isEmpty { body["lang"] = .string(context.lang) }
        let installID = st.persisted.installID
        return QueuedEvent(
            eid: Limits.uuid4(), ts: ts, vid: installID ?? launchVID, consent: installID != nil,
            uid: installID != nil ? st.userID : nil, body: JSON.object(body).text
        )
    }

    private func enqueue(_ events: [QueuedEvent]) {
        guard !events.isEmpty else { return }
        for e in events {
            if dryRun {
                log.debug("dry run: \(e.wire(sent: 0, consentNow: e.consent, launchVID: launchVID))")
            } else {
                log.debug("queued: \(e.body)")
                store.add(e)
            }
        }
        if !dryRun, store.count >= Self.flushAt { Task { await dispatcher.flush() } }
    }

    private func save(_ st: State) {
        guard st.ready, let data = try? JSONEncoder().encode(st.persisted) else { return }
        Storage.write(data, to: storage.state)
    }
}
