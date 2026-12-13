import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct TransportResponse: Sendable {
    let status: Int
    /// Header names in lower case.
    let headers: [String: String]
    let body: Data
}

/// Sends one request. Injectable for tests.
protocol Transport: Sendable {
    func post(_ body: Data, to url: URL, headers: [String: String]) async throws -> TransportResponse
}

/// URLSession without cookies, cache or credentials.
final class URLSessionTransport: Transport, @unchecked Sendable {
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 20
        session = URLSession(configuration: config)
    }

    func post(_ body: Data, to url: URL, headers: [String: String]) async throws -> TransportResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        return try await withCheckedThrowingContinuation { cont in
            session.dataTask(with: request) { data, response, error in
                guard let http = response as? HTTPURLResponse else {
                    return cont.resume(throwing: error ?? URLError(.badServerResponse))
                }
                var headers: [String: String] = [:]
                for (k, v) in http.allHeaderFields {
                    if let k = k as? String, let v = v as? String { headers[k.lowercased()] = v }
                }
                cont.resume(returning: TransportResponse(status: http.statusCode, headers: headers, body: data ?? Data()))
            }.resume()
        }
    }
}

/// Sends the queue in batches, one request at a time, and handles the collector's answers (wire protocol v1):
/// 2xx done; 400 drop the events the problem body lists as invalid and resend the rest (without that list: each
/// event once alone, then drop the failing ones); 413 split; 429 wait for Retry-After (at least 1 s); 5xx and network
/// errors keep the queue and back off exponentially (2 s to 5 min, with jitter). Events no longer queued when their
/// turn comes (opt-out) are not sent; events rewritten meanwhile (consent withdrawn) are sent as rewritten.
actor Dispatcher {
    static let minBackoff: Double = 2
    static let maxBackoff: Double = 300
    /// Upper bound for a server's Retry-After.
    static let maxRetryAfter: Double = 24 * 60 * 60

    private let store: EventStore
    private let transport: Transport
    private let url: URL
    private let headers: [String: String]
    /// Whether the user consents now (it may have changed since an event was queued).
    private let consentNow: @Sendable () -> Bool
    private let launchVID: String
    private let now: @Sendable () -> Date
    private let random: @Sendable () -> Double
    private let log: Log
    private let autoRetry: Bool

    private var running: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var failures = 0
    /// The current block is a 429's Retry-After, which `force` respects too.
    private var rateLimited = false

    /// While set and in the future, automatic sends wait (backoff or Retry-After).
    private(set) var blockedUntil: Date?

    init(
        store: EventStore, transport: Transport, url: URL, headers: [String: String],
        consentNow: @escaping @Sendable () -> Bool, launchVID: String,
        now: @escaping @Sendable () -> Date = Date.init,
        random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
        log: Log, autoRetry: Bool = true
    ) {
        self.store = store
        self.transport = transport
        self.url = url
        self.headers = headers
        self.consentNow = consentNow
        self.launchVID = launchVID
        self.now = now
        self.random = random
        self.log = log
        self.autoRetry = autoRetry
    }

    /// Sends until the queue is empty or a request fails. `force` ignores a running backoff, not a 429's Retry-After.
    /// Concurrent calls wait for the running send.
    func flush(force: Bool = false) async {
        if let running { return await running.value }
        if let b = blockedUntil, now() < b, !force || rateLimited { return }
        let task = Task { await self.run() }
        running = task
        await task.value
        running = nil
    }

    private func run() async {
        while true {
            let consent = consentNow() // read outside the store's lock
            let batch = store.batch(now: ms(now())) {
                $0.wire(sent: 9_999_999_999_999, consentNow: consent, launchVID: launchVID).utf8.count
            }
            if batch.isEmpty { return }
            if !(await send(batch)) { return }
        }
    }

    /// Sends those of `events` that are still queued, as queued now; false stops the run (the queue is kept and a
    /// retry is scheduled).
    private func send(_ events: [QueuedEvent]) async -> Bool {
        let batch = store.current(events)
        if batch.isEmpty { return true }
        let res = await post(batch)
        let status = res?.status ?? 0
        switch status {
        case 200..<300:
            store.remove(batch)
            failures = 0
            blockedUntil = nil
            return true
        case 400 where batch.count > 1:
            guard let invalid = Self.invalid(res?.body, count: batch.count) else {
                log.debug("400 without a list of invalid events, sending them one by one")
                for e in batch {
                    if !(await send([e])) { return false }
                }
                return true
            }
            // The whole request was rejected: drop the listed events, resend the others at once.
            for (i, detail) in invalid.sorted(by: { $0.key < $1.key }) {
                log.debug("dropped an event the collector rejects: \(detail)")
                store.remove([batch[i]])
            }
            let rest = batch.indices.filter { invalid[$0] == nil }.map { batch[$0] }
            return rest.isEmpty ? true : await send(rest)
        case 413 where batch.count > 1:
            let half = batch.count / 2
            guard await send(Array(batch[..<half])) else { return false }
            return await send(Array(batch[half...]))
        case 400, 413: // a single event the collector rejects: retrying cannot help
            log.debug("dropped an event the collector rejects (\(status)): \(String(decoding: res?.body ?? Data(), as: UTF8.self))")
            store.remove(batch)
            return true
        case 429:
            let secs = res?.headers["retry-after"].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            let wait = if let secs, secs >= 0 { min(max(secs, 1), Self.maxRetryAfter) } else { backoff() }
            block(wait, rateLimited: true)
            return false
        default:
            block(backoff())
            return false
        }
    }

    /// The `invalid` member of a 400 problem body (`[{index, detail}]`) as index → detail, or nil when it is
    /// missing, unreadable or names no event of this batch (then the caller retries one by one, so it cannot loop).
    static func invalid(_ body: Data?, count: Int) -> [Int: String]? {
        struct Problem: Decodable {
            struct Entry: Decodable { let index: Int; let detail: String? }
            let invalid: [Entry]?
        }
        guard let body, let entries = (try? JSONDecoder().decode(Problem.self, from: body))?.invalid else { return nil }
        var out: [Int: String] = [:]
        for e in entries where e.index >= 0 && e.index < count { out[e.index] = e.detail ?? "" }
        return out.isEmpty ? nil : out
    }

    private func post(_ batch: [QueuedEvent]) async -> TransportResponse? {
        // `sent`: the device clock at this attempt (fresh per attempt, never queued). The collector shifts each `ts`
        // by server time − sent, so a wrong device clock does not misdate or drop events.
        let sent = ms(now())
        let consent = consentNow()
        let body = "[" + batch.map { $0.wire(sent: sent, consentNow: consent, launchVID: launchVID) }
            .joined(separator: ",") + "]"
        do {
            let res = try await transport.post(Data(body.utf8), to: url, headers: headers)
            log.debug("POST \(batch.count) event(s): \(res.status)")
            return res
        } catch {
            log.debug("POST failed: \(error)")
            return nil
        }
    }

    private func backoff() -> Double {
        failures += 1
        let base = min(Self.minBackoff * pow(2, Double(min(failures - 1, 20))), Self.maxBackoff)
        return base * (0.5 + random() * 0.5) // equal jitter
    }

    private func block(_ seconds: Double, rateLimited: Bool = false) {
        blockedUntil = now().addingTimeInterval(seconds)
        self.rateLimited = rateLimited
        log.debug("retrying in \(Int(seconds * 1000)) ms")
        retry?.cancel()
        guard autoRetry else { return }
        retry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if Task.isCancelled { return }
            await self?.retryNow()
        }
    }

    private func retryNow() async {
        blockedUntil = nil
        await flush()
    }
}

func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded(.down)) }
