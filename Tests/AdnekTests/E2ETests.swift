import Foundation
import XCTest
@testable import Adnek

/// Records requests and can lose responses: the request reaches the server, the app sees a network error.
final class E2ETransport: Transport, @unchecked Sendable {
    private let real = URLSessionTransport()
    private let state = Locked((posts: [[[String: Any]]](), lose: 0))

    var posts: [[[String: Any]]] { state.withLock { $0.posts } }
    func loseNext(_ n: Int) { state.withLock { $0.lose = n } }

    func post(_ body: Data, to url: URL, headers: [String: String]) async throws -> TransportResponse {
        let events = (try? JSONSerialization.jsonObject(with: body)) as? [[String: Any]] ?? []
        state.withLock { $0.posts.append(events) }
        let res = try await real.post(body, to: url, headers: headers)
        let lost = state.withLock { s -> Bool in
            defer { s.lose = max(0, s.lose - 1) }
            return s.lose > 0
        }
        if lost { throw URLError(.networkConnectionLost) }
        return res
    }
}

struct CheckoutError: Error, CustomStringConvertible {
    var description: String { "payment declined for max.mustermann@example.org, card 4111111111111111" }
}

/// The real tracker, dispatcher and URLSession transport against a running adnek, launch by launch like an app.
/// Opt-in: `ADNEK_E2E_URL=http://host:port ADNEK_E2E_SITE=1 swift test --filter E2E` on a fresh app site with the
/// domain `com.example.shop`, a manual goal 1 and user ids enabled. Takes about 35 s. It adds (today): 8 visits,
/// 15 screen views, 2 installs, 1 update, 4 exceptions in 2 groups (2 crashes), crash-free visits 75 %, 1 order
/// (34.70) from the newsletter/email/xmas campaign, 1 consented visit with 1 user; /skew, /resend-fast and
/// /resend-late once each, no /opted-out.
final class E2ETests: XCTestCase {
    var base = ""
    var site = 0
    let transport = E2ETransport()
    var last: Tracker?

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["ADNEK_E2E_URL"], let id = env["ADNEK_E2E_SITE"].flatMap(Int.init) else {
            throw XCTSkip("set ADNEK_E2E_URL and ADNEK_E2E_SITE to run against a server")
        }
        (base, site) = (url, id)
    }

    override func tearDown() { Adnek.use(nil) }

    /// A new launch of the app on the device whose files are in `dir`; `clock` shifts the device clock (seconds).
    @MainActor
    func launch(_ dir: URL, version: String, build: String, clock: Double = 0, offline: Bool = false) -> Tracker {
        last?.store.persistNow()
        var ctx = AppContext.current(appID: "com.example.shop")
        (ctx.version, ctx.build) = (version, build)
        let url = URL(string: (offline ? "http://127.0.0.1:9" : base) + "/api/event")!
        let t = Tracker(
            siteID: site, eventURL: url, context: ctx, storage: Storage(directory: dir), transport: transport,
            now: { Date().addingTimeInterval(clock) }, autoRetry: false
        )
        t.store.reload()
        Adnek.use(t)
        last = t
        return t
    }

    func queueFile(_ t: Tracker) throws -> [QueuedEvent] {
        t.store.persistNow()
        guard let data = try? Data(contentsOf: t.storage.queue!) else { return [] }
        return try JSONDecoder().decode([QueuedEvent].self, from: data)
    }

    func checkout() { Adnek.trackException(CheckoutError()) }

    @MainActor
    func testAppAgainstServer() async throws {
        let phone = tempDir(), other = tempDir()
        let now = Date().timeIntervalSince1970

        // 1. Fresh install of 1.2.0 (42) from a newsletter link, cookieless; a user id without consent is not sent.
        let l1 = launch(phone, version: "1.2.0", build: "42")
        XCTAssertTrue(l1.context.userAgent.hasPrefix("adnek-ios/\(sdkVersion)"))
        Adnek.setUserID("user-42")
        Adnek.trackDeepLink(URL(string: "shop://open?utm_source=newsletter&utm_medium=email&utm_campaign=xmas&token=secret")!)
        Adnek.trackScreen("Home")
        Adnek.trackScreen("Product Detail")
        Adnek.trackScreen("Checkout")
        Adnek.trackEvent("add_to_wishlist", value: 2, props: ["sku": "MUG-1", "count": 3])
        Adnek.trackGoal(1, revenue: 10)
        Adnek.trackSearch("red mug", count: 0)
        let mug = AdnekItem(sku: "MUG-1", name: "Red mug", category: "Kitchen", price: 12.5, quantity: 2)
        Adnek.trackProductView(mug)
        Adnek.trackCartUpdate([mug], total: 25)
        Adnek.trackOrder(id: "A-10023", revenue: 34.70, items: [mug], shipping: 4.95, currency: "EUR")
        for _ in 0..<2 { checkout() } // two identical traces
        let q1 = try queueFile(l1)
        XCTAssertEqual(q1.count, 12)
        XCTAssertTrue(q1.allSatisfy { !$0.consent && $0.uid == nil && $0.vid == l1.launchVID })
        XCTAssertTrue(q1[0].body.contains("\"type\":\"app_install\""))
        XCTAssertTrue(q1[0].body.contains("utm_campaign=xmas") && !q1[0].body.contains("secret"))
        XCTAssertFalse(q1.contains { $0.body.contains("example.org") || $0.body.contains("4111111111111111") }, "scrubbed on the device")
        await Adnek.flush()
        XCTAssertEqual(l1.store.count, 0, "accepted")

        // 2. Three hours earlier and offline: everything stays queued; then a crash (written as the handler would).
        let l2 = launch(phone, version: "1.2.0", build: "42", clock: -3 * 3600, offline: true)
        Adnek.trackScreen("Home")
        for i in 0..<25 { Adnek.trackEvent("scroll_item", props: ["i": i]) }
        Adnek.trackScreen("Cart")
        await Adnek.flush()
        XCTAssertEqual(l2.store.count, 27, "kept while offline")
        try appleCrash(at: Int(now) - 3 * 3600 + 60, load: "0x0000000102f40000").write(to: l2.storage.crash!, atomically: true, encoding: .utf8)

        // 3. Update to 1.3.0 (50): the queue and the crash go out; consent on, user id.
        let l3 = launch(phone, version: "1.3.0", build: "50")
        Adnek.setConsent(true)
        Adnek.setUserID("user-42")
        Adnek.trackScreen("Home")
        Adnek.trackScreen("Settings")
        let installID = try XCTUnwrap(l3.visitorID == l3.launchVID ? nil : l3.visitorID)
        let q3 = try queueFile(l3)
        XCTAssertEqual(q3.count, 27 + 4) // offline queue, crash, update, two screens
        let crash = try XCTUnwrap(q3.first { $0.body.contains("\"type\":\"exception\"") })
        XCTAssertEqual(crash.ts, Int64(now - 3 * 3600 + 60) * 1000, "a recent crash keeps its time")
        XCTAssertTrue(crash.body.contains("\"version\":\"1.2.0\""), "with the crashed launch's version")
        XCTAssertTrue(q3.suffix(3).allSatisfy { $0.consent && $0.uid == "user-42" && $0.vid == installID })
        await Adnek.flush()
        XCTAssertEqual(l3.store.count, 0)

        // 4. Next launch, consent kept: same visitor. Then consent off rewrites the stored queue.
        let l4 = launch(phone, version: "1.3.0", build: "50")
        Adnek.setUserID("user-42")
        XCTAssertEqual(l4.visitorID, installID)
        Adnek.trackScreen("Orders")
        await Adnek.flush()
        Adnek.trackScreen("Profile")
        XCTAssertTrue(try queueFile(l4).allSatisfy { $0.consent && $0.uid == "user-42" })
        Adnek.setConsent(false)
        let q4 = try queueFile(l4)
        XCTAssertEqual(q4.count, 1)
        XCTAssertTrue(q4.allSatisfy { !$0.consent && $0.uid == nil && $0.vid == l4.launchVID }, "revoke rewrites queue.json")
        await Adnek.flush()
        XCTAssertEqual(l4.store.count, 0)

        // 5. Device clock three days behind: `sent` corrects it.
        let l5 = launch(phone, version: "1.3.0", build: "50", clock: -3 * 86400)
        Adnek.trackScreen("Skew")
        await Adnek.flush()
        XCTAssertEqual(l5.store.count, 0, "not dropped as stale")

        // 6. Lost responses: the same eid again, at once and after 31 s. Then a batch with an invalid event. Opt-out.
        let l6 = launch(phone, version: "1.3.0", build: "50")
        var before = transport.posts.count
        Adnek.trackScreen("Resend Fast")
        transport.loseNext(1)
        await Adnek.flush()
        XCTAssertEqual(l6.store.count, 1, "kept after a lost response")
        await Adnek.flush()
        Adnek.trackScreen("Resend Late")
        transport.loseNext(1)
        await Adnek.flush()
        try await Task.sleep(nanoseconds: 31_000_000_000)
        await Adnek.flush()
        XCTAssertEqual(l6.store.count, 0)
        let resent = transport.posts[before...].map { $0[0]["eid"] as! String }
        XCTAssertEqual(resent.count, 4)
        XCTAssertEqual(resent[0], resent[1])
        XCTAssertEqual(resent[2], resent[3])

        Adnek.trackScreen("Before 400")
        l6.store.add(QueuedEvent(
            eid: Limits.uuid4(), ts: ms(Date()), vid: l6.launchVID, consent: false, uid: nil,
            body: "{\"site\":\(site),\"type\":\"exception\",\"url\":\"app://com.example.shop/before-400\"}"
        ))
        Adnek.trackScreen("After 400")
        before = transport.posts.count
        await Adnek.flush()
        XCTAssertEqual(l6.store.count, 0, "invalid event dropped, the others resent")
        XCTAssertEqual(transport.posts[before...].map(\.count), [3, 2])

        Adnek.setOptOut(true)
        before = transport.posts.count
        Adnek.trackScreen("Opted Out")
        await Adnek.flush()
        XCTAssertEqual(transport.posts.count, before, "nothing sent after opt-out")
        XCTAssertTrue(try queueFile(l6).isEmpty)

        // 7. Another device: install of 1.3.0 with a crash from two days ago (sent as of the launch, `crashed_at`);
        // same frames at another load address (ASLR) as the first crash.
        try appleCrash(at: Int(now) - 2 * 86400, load: "0x00000001049c0000", version: "1.3.0", build: "50")
            .write(to: Storage(directory: other).crash!, atomically: true, encoding: .utf8)
        let b = launch(other, version: "1.3.0", build: "50")
        Adnek.trackScreen("Home")
        let qb = try queueFile(b)
        let old = try XCTUnwrap(qb.first { $0.body.contains("\"type\":\"exception\"") })
        XCTAssertGreaterThanOrEqual(old.ts, Int64(now) * 1000, "sent as of the launch")
        XCTAssertTrue(old.body.contains("crashed_at"))
        await Adnek.flush()
        XCTAssertEqual(b.store.count, 0)
        last?.store.persistNow()
    }

    /// An uncaught NSException's crash file with unsymbolicated Apple frames (`Image + offset`).
    func appleCrash(at seconds: Int, load: String, version: String = "1.2.0", build: String = "42") -> String {
        """
        type NSInvalidArgumentException
        ts \(seconds)
        version \(version)
        build \(build)
        message -[__NSCFNumber length]: unrecognized selector sent to instance 0x8000000000000000
        stack
        0   CoreFoundation                      0x00000001804f0f0c __exceptionPreprocess + 164
        1   libobjc.A.dylib                     0x000000018001ec04 objc_exception_throw + 88
        2   Shop                                \(load) Shop + 12345678
        3   Shop                                \(load) Shop + 23456789
        4   UIKitCore                           0x0000000185a2b6f4 -[UIApplication sendAction:to:from:forEvent:] + 96
        """
    }
}
