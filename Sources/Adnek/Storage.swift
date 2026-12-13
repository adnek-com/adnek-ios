import Foundation

/// One queued event. `body` is the encoded event without the fields that depend on the moment of sending or on the
/// consent at that moment; `wire(sent:consentNow:launchVID:)` adds them.
struct QueuedEvent: Codable, Sendable, Equatable {
    /// The event's `eid` (UUID v4): created when queued, kept for every retry, so the server stores it once.
    let eid: String
    /// Client time of the event, Unix ms.
    let ts: Int64
    /// The visitor id at queue time: the install id with consent, else the id of that launch.
    let vid: String
    let consent: Bool
    let uid: String?
    /// The other fields as a JSON object (`{"site":…}`).
    let body: String

    /// The event as sent. `sent` is the device clock of this attempt. Consent withdrawn after queueing: the event
    /// goes out with the current launch's id, without the install id and user id.
    func wire(sent: Int64, consentNow: Bool, launchVID: String) -> String {
        let keep = consent && consentNow
        var head = "\"sent\":\(sent),\"eid\":\"\(eid)\",\"vid\":\"\(consent && !keep ? launchVID : vid)\""
        if keep {
            head += ",\"consent\":true"
            if let uid { head += ",\"uid\":" + JSON.string(uid).text }
        }
        return "{" + head + "," + body.dropFirst()
    }

    /// The event without install id, user id and consent flag, with `launchVID` (consent withdrawn after queueing).
    func withoutConsent(launchVID: String) -> QueuedEvent {
        consent ? QueuedEvent(eid: eid, ts: ts, vid: launchVID, consent: false, uid: nil, body: body) : self
    }
}

/// Files in `Application Support/adnek/<app id>/`, excluded from backups (a restored device is a new install) and
/// protected until the first unlock after a reboot (the queue must be writable in the background).
struct Storage: Sendable {
    let directory: URL?

    var queue: URL? { directory?.appendingPathComponent("queue.json") }
    var state: URL? { directory?.appendingPathComponent("state.json") }
    var crash: URL? { directory?.appendingPathComponent("crash.txt") }

    static func `default`(appID: String) -> Storage {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return Storage(directory: nil)
        }
        return Storage(directory: base.appendingPathComponent("adnek", isDirectory: true)
            .appendingPathComponent(appID, isDirectory: true))
    }

    func prepare() {
        guard var dir = directory else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #if canImport(Darwin)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        #endif
    }

    /// The file's contents; `.unreadable` when it exists but cannot be read (before the first unlock after a
    /// reboot), so callers neither treat it as empty nor overwrite it.
    static func read(_ url: URL?) -> ReadResult {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url) else { return .unreadable }
        return .data(data)
    }

    enum ReadResult { case missing, unreadable, data(Data) }

    static func write(_ data: Data, to url: URL?) {
        guard let url else { return }
        #if canImport(Darwin)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = [.atomic]
        #endif
        try? data.write(to: url, options: options)
    }
}

/// Small state persisted across launches.
struct PersistedState: Codable, Sendable, Equatable {
    var optOut = false
    /// Random install id, only stored with consent.
    var installID: String?
    /// App version of the last launch (install and update detection).
    var version: String?
}

/// Persistent, bounded event queue, oldest first. Over `maxEvents` or `maxBytes` the oldest events are dropped;
/// events older than 24 hours are dropped before sending (the collector would reject them). The file is read on a
/// background queue (not on the main thread at launch) and left alone while it cannot be read (before the first
/// unlock); changes made meanwhile are applied to it when it is read. Changes are written asynchronously on a serial
/// queue, coalesced; `persistNow()` writes synchronously.
final class EventStore: @unchecked Sendable {
    static let maxAge: Int64 = 24 * 60 * 60 * 1000

    struct State {
        var items: [QueuedEvent] = []
        var saveScheduled = false
        /// The file was read (or is missing). Until then it is never written.
        var loaded = false
        /// Cleared, or rewritten, before the file was read: applied to the file's events when read.
        var cleared = false
        var rewrites: [@Sendable (QueuedEvent) -> QueuedEvent] = []
    }

    let maxEvents: Int
    let maxBytes: Int
    private let file: URL?
    private let io = DispatchQueue(label: "com.adnek.sdk.store")
    private let state = Locked(State())

    init(file: URL?, maxEvents: Int = 1000, maxBytes: Int = 2 * 1024 * 1024) {
        self.file = file
        self.maxEvents = maxEvents
        self.maxBytes = maxBytes
        io.async { self.load() }
    }

    /// Events in memory (without those of a file not read yet).
    var count: Int { state.withLock { $0.items.count } }
    var items: [QueuedEvent] {
        reload()
        return state.withLock { $0.items }
    }

    /// Reads the file if it was not readable before. Blocks: not for the main thread.
    func reload() {
        if !state.withLock({ $0.loaded }) { io.sync { load() } }
    }

    func add(_ event: QueuedEvent) {
        state.withLock { s in
            s.items.append(event)
            trim(&s)
        }
        scheduleSave()
    }

    /// The oldest events that fit one request: at most 50 events and `maxBytes` bytes as measured by `size`. Drops
    /// stale events first; `now` is the device clock that wrote `ts`, so a wrong device clock does not expire
    /// events (the collector corrects the clock with `sent`).
    func batch(now: Int64, maxBytes: Int = Limits.batchBytes, size: (QueuedEvent) -> Int) -> [QueuedEvent] {
        reload()
        let (out, dropped) = state.withLock { s -> ([QueuedEvent], Bool) in
            let before = s.items.count
            s.items.removeAll { $0.ts < now - Self.maxAge }
            var out: [QueuedEvent] = []
            var bytes = 2
            for e in s.items {
                let n = size(e) + 1
                if out.count == Limits.batchEvents || (!out.isEmpty && bytes + n > maxBytes) { break }
                out.append(e)
                bytes += n
            }
            return (out, s.items.count != before)
        }
        if dropped { scheduleSave() }
        return out
    }

    /// Those of `events` still queued, as queued now (by `eid`, in queue order).
    func current(_ events: [QueuedEvent]) -> [QueuedEvent] {
        let ids = Set(events.map(\.eid))
        return state.withLock { $0.items.filter { ids.contains($0.eid) } }
    }

    /// Removes sent (or dropped) events by `eid`, so a queue cleared or trimmed meanwhile stays consistent.
    func remove(_ events: [QueuedEvent]) {
        let ids = Set(events.map(\.eid))
        let changed = state.withLock { s -> Bool in
            let before = s.items.count
            s.items.removeAll { ids.contains($0.eid) }
            return s.items.count != before
        }
        if changed { scheduleSave() }
    }

    /// Replaces every queued event by `f(event)`, also those of a file not read yet.
    func rewrite(_ f: @escaping @Sendable (QueuedEvent) -> QueuedEvent) {
        state.withLock { s in
            s.items = s.items.map(f)
            if !s.loaded { s.rewrites.append(f) }
        }
        scheduleSave()
    }

    func clear() {
        state.withLock { s in
            s.items.removeAll()
            if !s.loaded { (s.cleared, s.rewrites) = (true, []) }
        }
        scheduleSave()
    }

    /// Writes pending changes now (app goes to the background or terminates).
    func persistNow() {
        io.sync { save() }
    }

    /// On `io` only.
    private func load() {
        guard !state.withLock({ $0.loaded }) else { return }
        var stored: [QueuedEvent] = []
        switch Storage.read(file) {
        case .missing: break
        case .unreadable: return
        case .data(let data): stored = (try? JSONDecoder().decode([QueuedEvent].self, from: data)) ?? [] // corrupt: start over
        }
        let changed = state.withLock { s -> Bool in
            if !s.cleared { s.items = s.rewrites.reduce(stored) { $0.map($1) } + s.items }
            (s.loaded, s.cleared, s.rewrites) = (true, false, [])
            trim(&s)
            return s.saveScheduled
        }
        if changed { save() }
    }

    private func trim(_ s: inout State) {
        var bytes = s.items.reduce(0) { $0 + $1.body.utf8.count }
        while s.items.count > maxEvents || (bytes > maxBytes && s.items.count > 1) {
            bytes -= s.items.removeFirst().body.utf8.count
        }
    }

    private func scheduleSave() {
        guard file != nil else { return }
        let schedule = state.withLock { s -> Bool in
            defer { s.saveScheduled = true }
            return !s.saveScheduled
        }
        if schedule { io.async { self.save() } }
    }

    // ponytail: rewrites the whole file (at most ~2 MB, usually a few events since the queue is sent every 30 s);
    // switch to an append-only log if profiles ever show it.
    /// On `io` only. Never writes a file that was not read: it may hold events not loaded yet.
    private func save() {
        let items = state.withLock { s -> [QueuedEvent]? in
            guard s.loaded else { return nil }
            s.saveScheduled = false
            return s.items
        }
        guard let items, let data = try? JSONEncoder().encode(items) else { return }
        Storage.write(data, to: file)
    }
}
