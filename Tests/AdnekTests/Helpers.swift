import Foundation
import XCTest
@testable import Adnek

/// A settable clock.
final class TestClock: @unchecked Sendable {
    private let value: Locked<Date>
    init(_ date: Date = Date(timeIntervalSince1970: 1_765_627_200)) { value = Locked(date) } // 2025-12-13 12:00 UTC
    var now: Date { value.withLock { $0 } }
    func advance(_ seconds: Double) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
    var ms: Int64 { Int64(now.timeIntervalSince1970 * 1000) }
}

/// Records every request (decoded events) and answers with `respond` (nil = network error). Each request moves
/// the clock on by one millisecond, so a later attempt has a later `sent`.
final class FakeTransport: Transport, @unchecked Sendable {
    typealias Event = [String: Any]
    private let state: Locked<(requests: [[Event]], respond: ([Event]) -> TransportResponse?)>
    let clock: TestClock

    init(clock: TestClock, respond: @escaping ([Event]) -> TransportResponse? = { _ in .status(202) }) {
        self.clock = clock
        state = Locked(([], respond))
    }

    var requests: [[Event]] { state.withLock { $0.requests } }

    func respond(_ f: @escaping ([Event]) -> TransportResponse?) { state.withLock { $0.respond = f } }

    func post(_ body: Data, to url: URL, headers: [String: String]) async throws -> TransportResponse {
        let events = try JSONSerialization.jsonObject(with: body) as! [Event]
        let res = state.withLock { s -> TransportResponse? in
            s.requests.append(events)
            return s.respond(events)
        }
        clock.advance(0.001)
        guard let res else { throw URLError(.notConnectedToInternet) }
        return res
    }
}

extension TransportResponse {
    static func status(_ code: Int, headers: [String: String] = [:], body: String = "") -> TransportResponse {
        TransportResponse(status: code, headers: headers, body: Data(body.utf8))
    }
}

func tempDir() -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("adnek-tests-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

let testContext = AppContext(
    appID: "com.example.shop", version: "1.0", build: "7", platform: "ios", os: "iOS", osVersion: "18.1",
    device: "iPhone15,2", deviceType: "mobile", screen: "390x844", lang: "de-DE"
)

func makeTracker(
    dir: URL, transport: FakeTransport, version: String = "1.0", dryRun: Bool = false
) -> Tracker {
    var ctx = testContext
    ctx.version = version
    let clock = transport.clock
    return Tracker(
        siteID: 7, eventURL: URL(string: "https://a.example/api/event")!, context: ctx, storage: Storage(directory: dir),
        transport: transport, dryRun: dryRun, now: { clock.now }, random: { 1 }, autoRetry: false
    )
}

/// A queued event with a JSON body `{"i":<i>}`.
func queued(_ i: Int, ts: Int64, consent: Bool = false, uid: String? = nil) -> QueuedEvent {
    QueuedEvent(eid: Limits.uuid4(), ts: ts, vid: "00000000000000a\(i % 10)", consent: consent, uid: uid, body: "{\"i\":\(i)}")
}
