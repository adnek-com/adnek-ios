import Foundation
import XCTest
@testable import Adnek

final class DispatcherTests: XCTestCase {
    var clock: TestClock!
    var transport: FakeTransport!
    var store: EventStore!

    override func setUp() {
        clock = TestClock()
        transport = FakeTransport(clock: clock)
        store = EventStore(file: nil)
    }

    func make(random: Double = 1) -> Dispatcher {
        let clock = clock!
        return Dispatcher(
            store: store, transport: transport, url: URL(string: "https://a.example/api/event")!, headers: [:],
            consentNow: { false }, launchVID: "bbbbbbbbbbbbbbbb", now: { clock.now }, random: { random },
            log: Log(enabled: false), autoRetry: false
        )
    }

    func fill(_ n: Int) {
        for i in 0..<n { store.add(queued(i, ts: clock.ms)) }
    }

    /// Event numbers per request.
    var sentIDs: [[Int]] { transport.requests.map { $0.map { $0["i"] as! Int } } }

    func testSuccessEmptiesTheQueueInBatchesOf50() async {
        fill(120)
        await make().flush()
        XCTAssertEqual(sentIDs.map(\.count), [50, 50, 20])
        XCTAssertEqual(store.count, 0)
    }

    func testSentIsFreshPerAttemptAndEidStable() async {
        fill(4)
        let start = clock.ms
        transport.respond { $0.count > 1 ? .status(413) : .status(202) } // split: several attempts
        await make().flush()
        XCTAssertEqual(transport.requests.count, 7) // 4, 2, 1, 1, 2, 1, 1
        let sents = transport.requests.map { Set($0.map { $0["sent"] as! Int }) }
        XCTAssertTrue(sents.allSatisfy { $0.count == 1 }, "one value per request")
        let values = sents.map { $0.first! }
        XCTAssertEqual(Set(values).count, values.count, "fresh per attempt")
        XCTAssertEqual(Int64(values[0]), start)
        let eids = transport.requests.flatMap { $0 }.reduce(into: [Int: Set<String>]()) { $0[$1["i"] as! Int, default: []].insert($1["eid"] as! String) }
        XCTAssertTrue(eids.values.allSatisfy { $0.count == 1 }, "a retry resends the same eid")
        XCTAssertEqual(store.count, 0)
    }

    func test400DropsListedEventsAndResendsTheRest() async {
        fill(5)
        transport.respond { events in
            events.count == 5
                ? .status(400, body: #"{"title":"Invalid payload","invalid":[{"index":1,"detail":"event 1: bad"},{"index":3,"detail":"event 3: bad"},{"index":9}]}"#)
                : .status(202)
        }
        await make().flush()
        XCTAssertEqual(sentIDs, [[0, 1, 2, 3, 4], [0, 2, 4]])
        XCTAssertEqual(store.count, 0)
    }

    func test400WithoutListSendsOneByOneAndDropsTheFailing() async {
        fill(3)
        transport.respond { events in
            events.count > 1 || events[0]["i"] as! Int == 1 ? .status(400, body: #"{"title":"Invalid payload"}"#) : .status(202)
        }
        await make().flush()
        XCTAssertEqual(sentIDs, [[0, 1, 2], [0], [1], [2]])
        XCTAssertEqual(store.count, 0)
    }

    func test413SplitsAndDropsASingleOversizedEvent() async {
        fill(4)
        transport.respond { events in events.contains { $0["i"] as! Int == 3 } || events.count > 2 ? .status(413) : .status(202) }
        await make().flush()
        XCTAssertEqual(sentIDs, [[0, 1, 2, 3], [0, 1], [2, 3], [2], [3]])
        XCTAssertEqual(store.count, 0, "event 3 alone is still too large: dropped")
    }

    func test429HonoursRetryAfterEvenWhenForced() async {
        fill(2)
        transport.respond { _ in .status(429, headers: ["retry-after": "120"]) }
        let d = make()
        await d.flush()
        let blocked = await d.blockedUntil
        XCTAssertEqual(blocked!.timeIntervalSince(clock.now), 120, accuracy: 0.01)
        XCTAssertEqual(store.count, 2)

        transport.respond { _ in .status(202) }
        await d.flush()
        await d.flush(force: true) // Adnek.flush(), a fatal error, a reconnect: the server asked to wait
        XCTAssertEqual(transport.requests.count, 1)
        clock.advance(120)
        await d.flush()
        XCTAssertEqual(store.count, 0)
        let cleared = await d.blockedUntil
        XCTAssertNil(cleared)
    }

    func testRetryAfterZeroWaitsASecond() async {
        fill(1)
        transport.respond { _ in .status(429, headers: ["retry-after": "0"]) }
        let d = make()
        await d.flush()
        let wait = await d.blockedUntil!.timeIntervalSince(clock.now)
        XCTAssertEqual(wait, 1, accuracy: 0.01, "no tight loop")
    }

    func testForceSkipsABackoffButNotARateLimit() async {
        fill(1)
        transport.respond { _ in .status(503) }
        let d = make()
        await d.flush()
        transport.respond { _ in .status(202) }
        await d.flush(force: true)
        XCTAssertEqual(store.count, 0, "a backoff after a server error does not stop Adnek.flush()")
    }

    func testEventsDeletedDuringASendAreNotResent() async {
        fill(4)
        transport.respond { [store] events in
            store!.clear() // opt-out while the request is in flight
            return events.count > 1 ? .status(413) : .status(202)
        }
        await make().flush()
        XCTAssertEqual(sentIDs, [[0, 1, 2, 3]], "the split halves are no longer queued")
    }

    func testServerErrorsAndNetworkErrorsBackOffExponentially() async {
        fill(1)
        transport.respond { _ in .status(503) }
        let d = make(random: 1) // jitter factor 1.0
        var waits: [Double] = []
        for i in 0..<10 {
            if i == 3 { transport.respond { _ in nil } } // network error: same handling
            await d.flush(force: true)
            waits.append(await d.blockedUntil!.timeIntervalSince(clock.now))
        }
        XCTAssertEqual(waits.map { $0.rounded() }, [2, 4, 8, 16, 32, 64, 128, 256, 300, 300])
        XCTAssertEqual(store.count, 1, "the queue is kept")

        transport.respond { _ in .status(500) }
        let jittered = make(random: 0) // factor 0.5
        await jittered.flush()
        let wait = await jittered.blockedUntil!.timeIntervalSince(clock.now)
        XCTAssertEqual(wait, 1, accuracy: 0.01)
    }

    func testInvalidListParsing() {
        XCTAssertEqual(Dispatcher.invalid(Data(#"{"invalid":[{"index":0,"detail":"x"}]}"#.utf8), count: 2), [0: "x"])
        XCTAssertNil(Dispatcher.invalid(Data(#"{"invalid":[{"index":5}]}"#.utf8), count: 2))
        XCTAssertNil(Dispatcher.invalid(Data("not json".utf8), count: 2))
        XCTAssertNil(Dispatcher.invalid(nil, count: 2))
    }
}
