import Foundation
import XCTest
@testable import Adnek

final class StoreTests: XCTestCase {
    func testDropsOldestOverEventAndByteBounds() {
        let store = EventStore(file: nil, maxEvents: 3, maxBytes: 1000)
        for i in 0..<5 { store.add(queued(i, ts: 1)) }
        XCTAssertEqual(store.items.map(\.body), ["{\"i\":2}", "{\"i\":3}", "{\"i\":4}"])

        let small = EventStore(file: nil, maxEvents: 100, maxBytes: 20)
        for i in 0..<5 { small.add(queued(i, ts: 1)) } // 7 bytes each
        XCTAssertEqual(small.items.map(\.body), ["{\"i\":3}", "{\"i\":4}"])
    }

    func testBatchLimitsAndStaleEvents() {
        let now: Int64 = 100 * 24 * 3600 * 1000
        let store = EventStore(file: nil)
        store.add(queued(0, ts: now - EventStore.maxAge - 1)) // stale
        for i in 1...60 { store.add(queued(i, ts: now)) }
        let batch = store.batch(now: now) { $0.body.utf8.count }
        XCTAssertEqual(batch.count, 50)
        XCTAssertEqual(batch.first?.body, "{\"i\":1}")
        XCTAssertEqual(store.count, 60, "the stale event is gone")

        let bytes = store.batch(now: now, maxBytes: 2 + 3 * 1001) { _ in 1000 }
        XCTAssertEqual(bytes.count, 3)
        let huge = store.batch(now: now, maxBytes: 10) { _ in 1000 }
        XCTAssertEqual(huge.count, 1, "an event bigger than the limit still goes alone (the server answers 413)")
    }

    func testRemoveByEventID() {
        let store = EventStore(file: nil)
        let a = queued(1, ts: 1), b = queued(2, ts: 1)
        store.add(a)
        store.add(b)
        store.remove([a])
        XCTAssertEqual(store.items, [b])
    }

    func testPersistsAcrossInstances() {
        let file = tempDir().appendingPathComponent("queue.json")
        let store = EventStore(file: file)
        let a = queued(1, ts: 5, consent: true, uid: "u-1")
        store.add(a)
        store.add(queued(2, ts: 6))
        store.remove([store.items[1]])
        store.persistNow()
        XCTAssertEqual(EventStore(file: file).items, [a])
        store.clear()
        store.persistNow()
        XCTAssertEqual(EventStore(file: file).items, [])
    }

    func testUnreadableFileIsNotOverwritten() throws {
        let dir = tempDir()
        let file = dir.appendingPathComponent("queue.json")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true) // exists, unreadable as data
        let store = EventStore(file: file)
        store.add(queued(1, ts: 1))
        store.persistNow()
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path, isDirectory: &isDir) && isDir.boolValue)
    }

    func testWireAddsSentAndHandlesWithdrawnConsent() throws {
        let e = QueuedEvent(eid: "e", ts: 1, vid: "aaaaaaaaaaaaaaaa", consent: true, uid: "user \"1\"", body: "{\"site\":7}")
        let kept = try decode(e.wire(sent: 99, consentNow: true, launchVID: "bbbbbbbbbbbbbbbb"))
        XCTAssertEqual(kept["sent"] as? Int, 99)
        XCTAssertEqual(kept["eid"] as? String, "e")
        XCTAssertEqual(kept["vid"] as? String, "aaaaaaaaaaaaaaaa")
        XCTAssertEqual(kept["consent"] as? Bool, true)
        XCTAssertEqual(kept["uid"] as? String, "user \"1\"")
        XCTAssertEqual(kept["site"] as? Int, 7)

        let withdrawn = try decode(e.wire(sent: 99, consentNow: false, launchVID: "bbbbbbbbbbbbbbbb"))
        XCTAssertEqual(withdrawn["vid"] as? String, "bbbbbbbbbbbbbbbb")
        XCTAssertNil(withdrawn["consent"])
        XCTAssertNil(withdrawn["uid"])

        let cookieless = QueuedEvent(eid: "e", ts: 1, vid: "cccccccccccccccc", consent: false, uid: nil, body: "{\"site\":7}")
        let other = try decode(cookieless.wire(sent: 1, consentNow: true, launchVID: "bbbbbbbbbbbbbbbb"))
        XCTAssertEqual(other["vid"] as? String, "cccccccccccccccc", "an earlier launch's id stays with its events")
    }

    private func decode(_ s: String) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(s.utf8)) as! [String: Any]
    }
}
