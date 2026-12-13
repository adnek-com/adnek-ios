import Foundation
import XCTest
@testable import Adnek

final class LimitsTests: XCTestCase {
    func testClipCountsUnicodeScalars() {
        XCTAssertEqual(Limits.clip("abc", 5), "abc")
        XCTAssertEqual(Limits.clip("ab😀cd", 3), "ab😀")
        XCTAssertEqual(Limits.clipBytes("ab😀", 5), "ab") // the emoji has 4 bytes: not cut in half
        XCTAssertEqual(Limits.clipBytes("ab😀", 6), "ab😀")
    }

    func testCleanProps() {
        let props: [String: String?] = ["plan": "pro", "bad key": "x", "nil": nil, "long": String(repeating: "a", count: 300)]
        let out = Limits.cleanProps(props)!
        XCTAssertEqual(out["plan"], .string("pro"))
        XCTAssertNil(out["bad key"])
        XCTAssertNil(out["nil"])
        XCTAssertEqual(out["long"], .string(String(repeating: "a", count: 256)))
        let many = Dictionary(uniqueKeysWithValues: (0..<40).map { ("k\($0)", Optional("v")) })
        XCTAssertEqual(Limits.cleanProps(many)?.count, 30)
        XCTAssertNil(Limits.cleanProps(["bad key": "x"]))
    }

    func testSlugPath() {
        XCTAssertEqual(Limits.slugPath("Order History"), "order-history")
        XCTAssertEqual(Limits.slugPath("/Products/Detail/"), "products/detail")
        XCTAssertEqual(Limits.slugPath("Checkout // Payment!"), "checkout/payment")
        XCTAssertEqual(Limits.slugPath("Über uns"), "über-uns")
        XCTAssertEqual(Limits.slugPath("v1.2_beta-x"), "v1.2_beta-x")
        XCTAssertEqual(Limits.slugPath("  "), "")
    }

    func testScrub() {
        XCTAssertEqual(Limits.scrub("user jane.doe+x@example.co.uk failed"), "user <email> failed")
        XCTAssertEqual(Limits.scrub("card 4111111111111111, phone 0301234567"), "card <num>, phone <num>")
        XCTAssertEqual(Limits.scrub("order 123456 at 0x0000000104a3c123"), "order 123456 at 0x0000000104a3c123")
        XCTAssertEqual(Limits.scrub("addr 0x1000000000"), "addr 0x1000000000")
        XCTAssertEqual(Limits.scrub("3 Shop 0x0000000104a3c123 main + 1234567"), "3 Shop 0x0000000104a3c123 main + 1234567", "frame offsets stay")
    }

    func testIDs() {
        let uuid = Limits.uuid4()
        XCTAssertNotNil(uuid.range(of: "^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$", options: .regularExpression))
        XCTAssertNotEqual(Limits.uuid4(), uuid)
        let vid = Limits.randomHex()
        XCTAssertNotNil(vid.range(of: "^[0-9a-f]{16}$", options: .regularExpression))
    }

    func testValueChecks() {
        XCTAssertTrue(Limits.isCurrency("EUR"))
        XCTAssertFalse(Limits.isCurrency("eur"))
        XCTAssertFalse(Limits.isCurrency("EURO"))
        XCTAssertTrue(Limits.isMoney(0))
        XCTAssertFalse(Limits.isMoney(-1))
        XCTAssertFalse(Limits.isMoney(.nan))
        XCTAssertFalse(Limits.isMoney(2e12))
        XCTAssertTrue(Limits.isHTTPURL(URL(string: "https://example.org/a.pdf")!))
        XCTAssertFalse(Limits.isHTTPURL(URL(string: "mailto:a@example.org")!))
        XCTAssertFalse(Limits.isHTTPURL(URL(string: "https://example.org/" + String(repeating: "a", count: 2100))!))
    }

    func testEventURL() {
        let url = { (s: String, local: Bool) in Adnek.eventURL(URL(string: s)!, allowLocalHTTP: local)?.absoluteString }
        XCTAssertEqual(url("https://analytics.example.com", false), "https://analytics.example.com/api/event")
        XCTAssertEqual(url("https://example.com/adnek/?x=1", false), "https://example.com/adnek/api/event")
        XCTAssertNil(url("http://analytics.example.com", true))
        XCTAssertNil(url("http://localhost:8080", false))
        XCTAssertEqual(url("http://localhost:8080", true), "http://localhost:8080/api/event")
        XCTAssertNil(url("ftp://example.com", true))
    }

    func testCampaignQuery() {
        let q = Events.campaignQuery(URL(string: "shop://open?utm_source=news+letter&id=4&MTM_campaign=x%20y&pk_kwd=a%2Bb")!)
        XCTAssertEqual(q, "utm_source=news%2Bletter&MTM_campaign=x%20y&pk_kwd=a%2Bb")
        XCTAssertNil(Events.campaignQuery(URL(string: "shop://open?id=4")!))
    }

    func testUserAgentAndAppObject() {
        XCTAssertEqual(testContext.userAgent, "adnek-ios/\(sdkVersion) (iOS 18.1; iPhone15,2) com.example.shop/1.0")
        var odd = testContext
        odd.device = "Phone (ü)"
        odd.os = ""
        odd.osVersion = ""
        XCTAssertEqual(odd.userAgent, "adnek-ios/\(sdkVersion) (Phone) com.example.shop/1.0")
        let app = testContext.app
        XCTAssertEqual(app["sdk"], .string("ios/\(sdkVersion)"))
        XCTAssertEqual(app["os_version"], .string("18.1"))
        XCTAssertEqual(app["device_type"], .string("mobile"))
        XCTAssertEqual(AppContext(appID: "x").app.keys.sorted(), ["sdk"])
    }

    func testSDKVersionMatchesChangelog() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let changelog = try String(contentsOf: root.appendingPathComponent("CHANGELOG.md"), encoding: .utf8)
        XCTAssertTrue(changelog.contains("## \(sdkVersion)"), "CHANGELOG.md has no section for \(sdkVersion)")
    }
}
