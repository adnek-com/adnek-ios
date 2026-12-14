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
        Adnek.trackException(NSError(domain: "D", code: 1))
        await Adnek.flush()
        XCTAssertEqual(sent.map { $0["type"] as! String }, ["app_install", "event", "order", "exception"])
        XCTAssertEqual(sent[1]["props"] as? [String: String], ["plan": "pro", "yearly": "true", "n": "3"])
        XCTAssertTrue(Adnek.hasConsent)
        XCTAssertFalse(Adnek.isOptedOut)
    }

    @available(*, deprecated) // calls the deprecated trackError without a warning
    func testTrackErrorIsTrackException() async {
        let t = launch()
        Adnek.use(t)
        defer { Adnek.use(nil) }
        Adnek.trackException(NSError(domain: "A", code: 1), fatal: true)
        Adnek.trackError(NSError(domain: "B", code: 2), fatal: true)
        await Adnek.flush()
        let errors = sent.filter { $0["type"] as? String == "exception" }
        XCTAssertEqual(errors.map { $0["name"] as? String }, ["A", "B"])
        XCTAssertEqual(errors.map { $0["props"] as? [String: String] }, [
            ["message": "code 1", "fatal": "1"], ["message": "code 2", "fatal": "1"],
        ])
    }

    func testFlushAtTwentyEvents() async throws {
        let t = launch()
        for _ in 0..<(Tracker.flushAt - 1) { t.trackEvent() } // + app_install = 20
        for _ in 0..<100 where transport.requests.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(transport.requests.first?.count, Tracker.flushAt)
    }

    func testBeforeFirstUnlockNothingIsQueuedAndChoicesWait() async throws {
        let stateFile = dir.appendingPathComponent("state.json")
        try FileManager.default.createDirectory(at: stateFile, withIntermediateDirectories: true) // exists, unreadable
        let t = launch()
        t.trackEvent()
        t.setConsent(true)
        await t.flush()
        XCTAssertTrue(sent.isEmpty, "unknown opt-out and version: nothing is sent")
        XCTAssertEqual(t.store.count, 0)
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateFile.path, isDirectory: &isDir) && isDir.boolValue, "not overwritten")

        try FileManager.default.removeItem(at: stateFile) // first unlock
        try #"{"optOut":false,"version":"1.0"}"#.write(to: stateFile, atomically: true, encoding: .utf8)
        t.trackEvent()
        await t.flush()
        XCTAssertEqual(sent.map { $0["type"] as! String }, ["event"], "the stored version is known again: no install")
        XCTAssertEqual(sent[0]["consent"] as? Bool, true, "consent given meanwhile applies")
        XCTAssertTrue(launch().hasConsent, "and is stored")
    }

    func testBeforeFirstUnlockAStoredOptOutIsRespected() async throws {
        let stateFile = dir.appendingPathComponent("state.json")
        try FileManager.default.createDirectory(at: stateFile, withIntermediateDirectories: true)
        let t = launch()
        t.trackEvent()
        try FileManager.default.removeItem(at: stateFile)
        try #"{"optOut":true,"version":"1.0"}"#.write(to: stateFile, atomically: true, encoding: .utf8)
        t.retryLoad()
        t.trackEvent()
        await t.flush()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(t.isOptedOut)
    }

    func testRevokeRewritesTheStoredQueueAndRegrantStartsAfresh() async throws {
        transport.respond { _ in .status(503) }
        let t = launch()
        t.setConsent(true)
        let installID = t.visitorID
        t.setUserID("customer-1")
        t.trackEvent()
        t.setConsent(false)
        t.store.persistNow()
        let queue = try String(contentsOf: dir.appendingPathComponent("queue.json"), encoding: .utf8)
        XCTAssertFalse(queue.contains(installID), "the install id is gone from the device")
        XCTAssertFalse(queue.contains("customer-1"), "and the user id")

        t.setConsent(true) // a new install id: the old events stay without consent
        XCTAssertNotEqual(t.visitorID, installID)
        transport.respond { _ in .status(202) }
        await t.flush()
        let tap = try XCTUnwrap(sent.last { $0["type"] as? String == "event" })
        XCTAssertEqual(tap["vid"] as? String, t.launchVID)
        XCTAssertNil(tap["consent"])
        XCTAssertNil(tap["uid"])
    }

    func testExceptionsAreCappedPerTypeAndMinute() async {
        let t = launch()
        for _ in 0..<7 { t.track(Events.error(NSError(domain: "D", code: 1), fatal: false, stack: "")) }
        t.track(Events.error(NSError(domain: "E", code: 1), fatal: false, stack: ""))
        clock.advance(60)
        t.track(Events.error(NSError(domain: "D", code: 1), fatal: false, stack: ""))
        await t.flush()
        let names = sent.compactMap { $0["type"] as? String == "exception" ? $0["name"] as? String : nil }
        XCTAssertEqual(names, Array(repeating: "D", count: 5) + ["E", "D"])
    }

    func testStaleCrashWaitsForTheFirstScreenAndIsSentAsOfThisLaunchWithItsVersion() async throws {
        let crashTS = clock.ms / 1000 - 3 * 24 * 3600
        try "type SIGABRT\nts \(crashTS)\nversion 0.9\nbuild 3\nstack\n0 Shop 0x1\n"
            .write(to: dir.appendingPathComponent("crash.txt"), atomically: true, encoding: .utf8)
        let launchMS = clock.ms
        let t = launch()
        XCTAssertEqual(t.store.count, 0, "held like the install, not queued at app://<app id>/")
        clock.advance(5)
        t.trackScreen("Home")
        await t.flush()
        XCTAssertEqual(sent.map { $0["type"] as! String }, ["app_install", "exception", "pageview"])
        let crash = sent[1]
        XCTAssertEqual(crash["url"] as? String, "app://com.example.shop/home", "the first screen is the entry screen")
        XCTAssertEqual(crash["ts"] as? Int, Int(launchMS), "the launch time")
        let props = try XCTUnwrap(crash["props"] as? [String: String])
        XCTAssertEqual(props["crashed_at"], ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(crashTS))))
        XCTAssertEqual((crash["app"] as? [String: String])?["version"], "0.9", "the version that crashed")
        XCTAssertEqual((crash["app"] as? [String: String])?["build"], "3")
        XCTAssertEqual((sent[2]["app"] as? [String: String])?["version"], "1.0", "only the crash has it")
    }

    func testInstallIsNotLostWhenTheLaunchEndsBeforeItIsQueued() async {
        _ = launch() // killed before any event or send
        let next = launch()
        await next.flush()
        XCTAssertEqual(sent.map { $0["type"] as! String }, ["app_install"])
    }

    func testRepeatedOnAppearCountsOnce() async {
        let t = launch()
        t.trackScreen("Home", dedupe: true)
        t.trackScreen("Home", dedupe: true)
        clock.advance(2)
        t.trackScreen("Home", dedupe: true)
        t.trackScreen("Home") // trackScreen itself never dedupes
        await t.flush()
        XCTAssertEqual(sent.filter { $0["type"] as? String == "pageview" }.count, 3)
    }

    func testDimensionsGoWithEveryLaterEventUntilCleared() async {
        let t = launch()
        t.setDimension("plan", value: " pro ")
        t.setDimension("bad key", value: "x")
        t.trackScreen("Home")
        t.track(Events.event("signup", value: nil, props: ["plan": "trial"])!)
        t.track(Events.event("many", value: nil, props: Dictionary(uniqueKeysWithValues: (1...30).map { ("k\($0)", "v") }))!)
        t.setDimension("plan", value: nil)
        t.trackEvent()
        await t.flush()
        let props = sent.map { $0["props"] as? [String: String] }
        XCTAssertEqual(props[0]?["plan"], "pro", "the install event carries it too")
        XCTAssertEqual(props[1], ["plan": "pro"])
        XCTAssertEqual(props[2], ["plan": "trial"], "own props win")
        XCTAssertNil(props[3]?["plan"], "at most 30 props")
        XCTAssertNil(props[4], "cleared")
    }

    func testEveryEventCarriesTheNetworkTypeOfItsTime() async {
        let t = launch()
        t.trackEvent() // unknown yet: left out
        t.networkType.withLock { $0 = "cellular" }
        t.trackEvent()
        await t.flush()
        XCTAssertEqual(sent.map { ($0["app"] as? [String: Any])?["network_type"] as? String }, [nil, nil, "cellular"])
    }

    func testWebViewURLCarriesTheConsentedIDOnly() {
        let t = launch()
        let page = URL(string: "https://shop.example/a?x=a%20b&adnek_xd=old#top")!
        XCTAssertEqual(t.webViewURL(page).absoluteString, "https://shop.example/a?x=a%20b#top")
        t.setConsent(true)
        let seconds = String(Int64(clock.now.timeIntervalSince1970), radix: 36)
        XCTAssertEqual(t.webViewURL(page).absoluteString, "https://shop.example/a?x=a%20b&adnek_xd=\(t.visitorID).\(seconds)#top")
        XCTAssertEqual(t.webViewURL(URL(string: "mailto:a@example.com")!).absoluteString, "mailto:a@example.com")
        t.setOptOut(true)
        XCTAssertEqual(t.webViewURL(URL(string: "https://shop.example/")!).absoluteString, "https://shop.example/")
    }
}

private extension Tracker {
    func trackEvent() { track(Events.event("tap", value: nil, props: nil)!) }
}
