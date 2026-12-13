import Foundation
import XCTest
@testable import Adnek

final class TrackerTests: XCTestCase {
    var dir: URL!
    var clock: TestClock!
    var transport: FakeTransport!

    override func setUp() {
        dir = tempDir()
        clock = TestClock()
        transport = FakeTransport(clock: clock)
    }

    /// The events of every request, in order.
    var sent: [[String: Any]] { transport.requests.flatMap { $0 } }

    var last: Tracker?

    /// A new launch. The previous one's queue is written first (asynchronous writes would race the new launch's read).
    func launch(version: String = "1.0", dryRun: Bool = false) -> Tracker {
        last?.store.persistNow()
        let t = makeTracker(dir: dir, transport: transport, version: version, dryRun: dryRun)
        last = t
        return t
    }

    func testInstallAndUpdateGoWithTheFirstEventAndItsCampaign() async {
        let t = launch()
        clock.advance(5)
        t.trackDeepLink(URL(string: "https://example.com/sale?utm_source=newsletter&ref=x")!)
        t.trackScreen("Sale")
        t.trackScreen("Cart")
        await t.flush()
        XCTAssertEqual(sent.map { $0["type"] as! String }, ["app_install", "pageview", "pageview"])
        XCTAssertEqual(sent[0]["url"] as? String, "app://com.example.shop/sale?utm_source=newsletter")
        XCTAssertEqual(sent[1]["url"] as? String, "app://com.example.shop/sale?utm_source=newsletter")
        XCTAssertEqual(sent[2]["url"] as? String, "app://com.example.shop/cart", "the campaign goes with one screen only")
        XCTAssertLessThan(sent[0]["ts"] as! Int, sent[1]["ts"] as! Int, "the install keeps the launch time")

        let again = launch()
        again.trackEvent()
        await again.flush()
        XCTAssertEqual(sent.count, 4, "no install on the second launch")

        let updated = launch(version: "1.1")
        updated.trackEvent()
        await updated.flush()
        XCTAssertEqual(sent[4]["type"] as? String, "app_update")
        XCTAssertEqual((sent[4]["props"] as? [String: String])?["prev_version"], "1.0")
        XCTAssertEqual(sent[4]["url"] as? String, "app://com.example.shop/")
    }

    func testLaunchEventIsReleasedWithoutAnyEventOnFlush() async {
        let t = launch()
        await t.flush()
        XCTAssertEqual(sent.map { $0["type"] as! String }, ["app_install"])
    }

    func testCommonFieldsAndEventIDs() async {
        let t = launch()
        t.trackScreen("Order History")
        t.trackScreen("Payment", path: "Checkout/Payment")
        await t.flush()
        let screen = sent[1]
        XCTAssertEqual(screen["site"] as? Int, 7)
        XCTAssertEqual(screen["url"] as? String, "app://com.example.shop/order-history")
        XCTAssertEqual(screen["title"] as? String, "Order History")
        XCTAssertEqual(screen["ts"] as? Int, Int(clock.ms) - 1, "ts is the time of the call (the request moved the clock)")
        XCTAssertEqual(screen["screen"] as? String, "390x844")
        XCTAssertEqual(screen["lang"] as? String, "de-DE")
        XCTAssertEqual((screen["app"] as? [String: String])?["platform"], "ios")
        XCTAssertEqual(sent[2]["url"] as? String, "app://com.example.shop/checkout/payment")
        let eids = sent.map { $0["eid"] as! String }
        XCTAssertEqual(Set(eids).count, eids.count)
        XCTAssertTrue(eids.allSatisfy { $0.range(of: "^[0-9a-f-]{36}$", options: .regularExpression) != nil })
    }

    func testEidIsKeptAcrossARestart() async {
        transport.respond { _ in .status(503) }
        let t = launch()
        t.trackEvent()
        await t.flush()
        t.store.persistNow()
        let first = sent.map { $0["eid"] as! String }

        transport.respond { _ in .status(202) }
        let next = launch()
        await next.flush()
        XCTAssertEqual(Array(sent.suffix(2)).map { $0["eid"] as! String }, first)
    }

    func testCookielessByDefault() async throws {
        let t = launch()
        t.setUserID("customer-1")
        t.trackEvent()
        await t.flush()
        XCTAssertFalse(t.hasConsent)
        XCTAssertEqual(sent[1]["vid"] as? String, t.launchVID)
        XCTAssertNil(sent[1]["consent"])
        XCTAssertNil(sent[1]["uid"], "the user id needs consent")
        let state = try String(contentsOf: dir.appendingPathComponent("state.json"), encoding: .utf8)
        XCTAssertFalse(state.contains(t.launchVID), "the per-launch id is never stored")

        let next = launch()
        XCTAssertNotEqual(next.visitorID, t.visitorID, "a new id per launch")
    }

    func testConsentPersistsAnInstallID() async {
        let t = launch()
        t.setConsent(true)
        t.setUserID("  customer-1 ")
        t.trackEvent()
        await t.flush()
        let installID = t.visitorID
        XCTAssertNotEqual(installID, t.launchVID)
        XCTAssertEqual(sent[1]["vid"] as? String, installID)
        XCTAssertEqual(sent[1]["consent"] as? Bool, true)
        XCTAssertEqual(sent[1]["uid"] as? String, "customer-1")

        let next = launch()
        XCTAssertTrue(next.hasConsent)
        XCTAssertEqual(next.visitorID, installID, "the same id on later launches")
        next.setConsent(false)
        XCTAssertEqual(launch().visitorID == installID, false, "withdrawn: the id is deleted")
    }

    func testWithdrawnConsentAppliesToQueuedEvents() async {
        let t = launch()
        t.setConsent(true)
        t.setUserID("customer-1")
        t.trackEvent()
        t.setConsent(false)
        await t.flush()
        XCTAssertEqual(sent[1]["vid"] as? String, t.launchVID)
        XCTAssertNil(sent[1]["consent"])
        XCTAssertNil(sent[1]["uid"])
    }

    func testOptOut() async {
        let t = launch()
        t.trackEvent()
        t.setOptOut(true)
        XCTAssertEqual(t.store.count, 0, "queued events are deleted")
        t.trackEvent()
        t.trackScreen("Home")
        await t.flush()
        XCTAssertTrue(sent.isEmpty)

        let next = launch()
        XCTAssertTrue(next.isOptedOut, "persisted")
        next.setOptOut(false)
        next.trackEvent()
        await next.flush()
        XCTAssertEqual(sent.map { $0["type"] as! String }, ["event"])
    }

    func testDryRunQueuesNothing() async {
        let t = launch(dryRun: true)
        t.trackEvent()
        await t.flush()
        XCTAssertEqual(t.store.count, 0)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testCrashOfThePreviousLaunchIsSentAsFatalException() async throws {
        let crashTS = clock.ms / 1000 - 60
        try "type SIGSEGV\nts \(crashTS)\nstack\n0 Shop 0x1a2b\n1 libswiftCore.dylib 0x99\n"
            .write(to: dir.appendingPathComponent("crash.txt"), atomically: true, encoding: .utf8)
        let t = launch()
        await t.flush()
        let crash = try XCTUnwrap(sent.first { $0["type"] as? String == "exception" })
        XCTAssertEqual(crash["name"] as? String, "SIGSEGV")
        XCTAssertEqual(crash["ts"] as? Int, Int(crashTS) * 1000)
        XCTAssertEqual(crash["props"] as? [String: String], ["message": "fatal signal SIGSEGV", "fatal": "1"])
        XCTAssertEqual(crash["stack"] as? String, "0 Shop 0x1a2b\n1 libswiftCore.dylib 0x99")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("crash.txt").path))
    }

    func testPublicAPIRoutesToTheRunningTracker() async {
        Adnek.trackEvent("before start") // only a warning
        let t = launch()
        Adnek.use(t)
        defer { Adnek.use(nil) }
        Adnek.setConsent(true)
        Adnek.trackEvent("signup", value: 2, props: ["plan": "pro", "yearly": true, "n": 3])
        Adnek.trackOrder(id: "A-1", revenue: 3, items: [AdnekItem(sku: "S", quantity: 1)])
        Adnek.trackError(NSError(domain: "D", code: 1))
        await Adnek.flush()
        XCTAssertEqual(sent.map { $0["type"] as! String }, ["app_install", "event", "order", "exception"])
        XCTAssertEqual(sent[1]["props"] as? [String: String], ["plan": "pro", "yearly": "true", "n": "3"])
        XCTAssertTrue(Adnek.hasConsent)
        XCTAssertFalse(Adnek.isOptedOut)
    }

    func testFlushAtTwentyEvents() async throws {
        let t = launch()
        for _ in 0..<(Tracker.flushAt - 1) { t.trackEvent() } // + app_install = 20
        for _ in 0..<100 where transport.requests.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(transport.requests.first?.count, Tracker.flushAt)
    }
}

private extension Tracker {
    func trackEvent() { track(Events.event("tap", value: nil, props: nil)!) }
}
