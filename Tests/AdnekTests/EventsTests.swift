import Foundation
import XCTest
@testable import Adnek

final class EventsTests: XCTestCase {
    func testEvent() {
        XCTAssertNil(Events.event("  ", value: nil, props: nil))
        let e = Events.event(" signup ", value: .nan, props: ["plan": "pro", "bad key": "x"])!
        XCTAssertEqual(e, Draft(type: "event", fields: ["name": .string("signup"), "props": .object(["plan": .string("pro")])]))
        XCTAssertEqual(Events.event("x", value: 2.5, props: nil)?.fields["value"], .double(2.5))
    }

    func testGoalSearchLinksContent() {
        XCTAssertNil(Events.goal(0, revenue: nil))
        XCTAssertNil(Events.goal(3, revenue: -1))
        XCTAssertEqual(Events.goal(3, revenue: 10), Draft(type: "event", fields: ["name": .string("goal:3"), "value": .double(10)]))
        XCTAssertEqual(
            Events.search("red mug", category: "Kitchen", count: 0)?.fields["props"],
            .object(["search": .string("red mug"), "search_cat": .string("Kitchen"), "search_count": .string("0")])
        )
        XCTAssertNil(Events.link("outlink", URL(string: "ftp://example.org")!))
        XCTAssertEqual(Events.link("download", URL(string: "https://example.org/a.pdf")!)?.fields["name"], .string("https://example.org/a.pdf"))
        XCTAssertEqual(
            Events.content("content_impression", "Hero", piece: "a.png", target: nil)?.fields["props"],
            .object(["content_name": .string("Hero"), "content_piece": .string("a.png")])
        )
        XCTAssertNil(Events.content("content_interaction", " ", piece: nil, target: nil))
    }

    func testEcommerce() {
        let mug = AdnekItem(sku: "MUG-01", name: "Mug", category: "Kitchen", price: 14.9, quantity: 2)
        XCTAssertEqual(
            Events.productView(mug)?.fields["items"],
            .array([.object(["sku": .string("MUG-01"), "name": .string("Mug"), "category": .string("Kitchen"), "price": .double(14.9)])]),
            "no quantity on a product view"
        )
        XCTAssertNil(Events.cartUpdate([AdnekItem(sku: "A", quantity: 0)], total: 1))
        XCTAssertNil(Events.cartUpdate([mug], total: .infinity))
        XCTAssertNil(Events.cartUpdate(Array(repeating: mug, count: 101), total: 1))
        XCTAssertNil(Events.order(id: "", revenue: 1, items: [], subtotal: nil, tax: nil, shipping: nil, discount: nil, currency: nil))
        XCTAssertNil(Events.order(id: "A-1", revenue: 1, items: [], subtotal: nil, tax: nil, shipping: nil, discount: nil, currency: "euro"))
        XCTAssertNil(Events.order(id: "A-1", revenue: 1, items: [], subtotal: nil, tax: -2, shipping: nil, discount: nil, currency: nil))
        let order = Events.order(id: "A-1", revenue: 34.7, items: [mug], subtotal: 29.8, tax: nil, shipping: 4.9, discount: nil, currency: "EUR")!
        XCTAssertEqual(order.type, "order")
        XCTAssertEqual(order.fields["order_id"], .string("A-1"))
        XCTAssertEqual(order.fields["revenue"], .double(34.7))
        XCTAssertEqual(order.fields["shipping"], .double(4.9))
        XCTAssertNil(order.fields["tax"])
        XCTAssertEqual(order.fields["currency"], .string("EUR"))
        XCTAssertTrue(JSON.object(order.fields).text.contains(#""price":14.9,"quantity":2"#))
    }

    enum CheckoutError: Error { case declined(account: String) }

    func testErrorsAreScrubbedAndClipped() {
        let e = Events.error(CheckoutError.declined(account: "jane@example.com 12345678"), fatal: false, stack: "frame for 98765432")
        XCTAssertEqual(e.fields["name"], .string("AdnekTests.EventsTests.CheckoutError"))
        XCTAssertEqual(e.fields["props"], .object(["message": .string(#"declined(account: "<email> <num>")"#), "fatal": .string("0")]))
        XCTAssertEqual(e.fields["stack"], .string("frame for <num>"))

        let ns = Events.error(NSError(domain: "NSURLErrorDomain", code: -1009, userInfo: ["url": "https://x.example/?mail=a@b.co"]), fatal: true, stack: "")
        XCTAssertEqual(ns.fields["name"], .string("NSURLErrorDomain"))
        XCTAssertEqual(ns.fields["props"], .object(["message": .string("code -1009"), "fatal": .string("1")]))
        XCTAssertNil(ns.fields["stack"])

        let big = Events.exception(type: String(repeating: "T", count: 300), message: String(repeating: "m", count: 300), stack: String(repeating: "s", count: 20000), fatal: false)
        XCTAssertEqual(big.fields["name"], .string(String(repeating: "T", count: 200)))
        if case .object(let p)? = big.fields["props"] { XCTAssertEqual(p["message"], .string(String(repeating: "m", count: 256))) }
        XCTAssertEqual(big.fields["stack"], .string(String(repeating: "s", count: 16 * 1024)))
    }
}
