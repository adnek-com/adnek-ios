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

    struct Launch {
        let type: String
        let fields: [String: JSON]
        let ts: Int64
    }

    struct State {
        var persisted: PersistedState
        /// False when the state file exists but could not be read (protected data before the first unlock).
        var stateWritable: Bool
        var userID: String?
        var screenURL: String
        /// Query of the last deep link, for the next screen view.
        var campaign: String?
        /// app_install / app_update of this launch, waiting for the first event (see `releaseLaunch`).
        var launch: Launch?
    }

    let siteID: Int
    let context: AppContext
    let store: EventStore
    let dispatcher: Dispatcher
    let storage: Storage
    let launchVID: String
    let dryRun: Bool
    private let log: Log
    private let now: @Sendable () -> Date
    private let state: Locked<State>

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
        storage.prepare()

        var persisted = PersistedState()
        var known = true
        switch Storage.read(storage.state) {
        case .missing: break
        case .unreadable: known = false
        case .data(let data): persisted = (try? JSONDecoder().decode(PersistedState.self, from: data)) ?? persisted
        }
        let state = Locked(State(persisted: persisted, stateWritable: known, screenURL: "app://\(context.appID)/"))
        self.state = state
        store = EventStore(file: storage.queue)
        dispatcher = Dispatcher(
            store: store, transport: transport, url: eventURL,
            headers: ["Content-Type": "application/json", "User-Agent": context.userAgent],
            consentNow: { state.withLock { $0.persisted.installID != nil } }, launchVID: launchVID,
            now: now, random: random, log: log, autoRetry: autoRetry
        )

        let ts = ms(now())
        state.withLock { st in
            // A crash of an earlier launch: queued as it is, it belongs to that launch, not to this launch's visit.
            let crash = CrashReport.take(from: storage.crash)
            if st.persisted.optOut {
                store.clear()
            } else if let crash {
                let draft = Events.exception(type: crash.type, message: crash.message, stack: crash.stack, fatal: true)
                enqueue([event(draft, ts: crash.ts, st: &st)])
            }
            guard known else { return } // unknown last version: no install or update this launch
            switch st.persisted.version {
            case nil:
                st.launch = Launch(type: "app_install", fields: [:], ts: ts)
            case let prev? where prev != context.version:
                st.launch = Launch(
                    type: "app_update", fields: ["props": .object(["prev_version": .string(Limits.clip(prev, Limits.propValue))])], ts: ts
                )
            default: break
            }
            if st.persisted.version != context.version {
                st.persisted.version = context.version
                save(st)
            }
        }
    }

    // MARK: Privacy

    var hasConsent: Bool { state.withLock { $0.persisted.installID != nil } }
    var isOptedOut: Bool { state.withLock { $0.persisted.optOut } }
    /// The visitor id sent now: the install id with consent, else the per-launch id.
    var visitorID: String { state.withLock { $0.persisted.installID ?? launchVID } }

    func setConsent(_ granted: Bool) {
        state.withLock { st in
            if granted {
                if st.persisted.installID == nil { st.persisted.installID = Limits.randomHex() }
            } else {
                st.persisted.installID = nil
            }
            save(st)
        }
    }

    func setOptOut(_ optOut: Bool) {
        state.withLock { st in
            st.persisted.optOut = optOut
            if optOut {
                st.launch = nil
                store.clear()
            }
            save(st)
        }
    }

    func setUserID(_ id: String?) {
        let id = id?.trimmingCharacters(in: .whitespacesAndNewlines)
        state.withLock { $0.userID = id == nil || id!.isEmpty ? nil : Limits.clip(id!, Limits.userID) }
    }

    // MARK: Tracking

    func trackScreen(_ name: String, path: String? = nil) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let slug = Limits.slugPath(path ?? name)
        if title.isEmpty && slug.isEmpty { return Log.warn("trackScreen needs a name") }
        let ts = ms(now())
        state.withLock { st in
            st.screenURL = Limits.clip("app://\(context.appID)/\(slug)", Limits.url)
            let query = st.campaign
            st.campaign = nil
            var url = st.screenURL
            if let query, url.count + query.count + 1 <= Limits.url { url += "?" + query }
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
        state.withLock { st in enqueue(launchEvent(url: nil, st: &st)) }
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
        guard !st.persisted.optOut else { return }
        let e = event(draft, ts: ts, st: &st)
        enqueue(launchEvent(url: draft.fields["url"] ?? .string(st.screenURL), st: &st) + [e])
        // A fatal error is sent at once: the app may not live much longer.
        if case .object(let props)? = draft.fields["props"], draft.type == "exception", props["fatal"] == .string("1"), !dryRun {
            Task { await dispatcher.flush(force: true) }
        }
    }

    /// app_install / app_update of this launch. It waits for the first event and takes its URL (with a deep link's
    /// campaign), so the install shares the visit, entry screen and campaign of the first screen instead of opening
    /// a visit of its own at `app://<app id>/`. Without an event it goes out with the next send.
    private func launchEvent(url: JSON?, st: inout State) -> [QueuedEvent] {
        guard let l = st.launch, !st.persisted.optOut else { return [] }
        st.launch = nil
        var draft = Draft(type: l.type, fields: l.fields)
        if let url { draft.fields["url"] = url }
        return [event(draft, ts: l.ts, st: &st)]
    }

    private func event(_ draft: Draft, ts: Int64, st: inout State) -> QueuedEvent {
        var body = draft.fields
        body["site"] = .int(siteID)
        body["type"] = .string(draft.type)
        if body["url"] == nil { body["url"] = .string(st.screenURL) }
        body["ts"] = .int(Int(ts))
        body["app"] = .object(context.app)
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
        guard st.stateWritable, let data = try? JSONEncoder().encode(st.persisted) else { return }
        Storage.write(data, to: storage.state)
    }
}
