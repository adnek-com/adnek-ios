import Foundation

// Client-side mirror of the collector's limits (POST /api/event, wire protocol v1): a value that breaks a rule is
// fixed (truncated) or the call is dropped here, so one bad event never gets a whole batch rejected.
enum Limits {
    static let batchEvents = 50
    static let batchBytes = 60 * 1024 // the collector rejects bodies over 64 KiB; room for brackets and commas
    static let url = 2048
    static let title = 512
    static let name = 200
    static let props = 30
    static let propValue = 256
    static let stackBytes = 16 * 1024
    static let userID = 200
    static let items = 100
    static let sku = 100
    static let orderID = 100
    static let money = 1e12
    static let quantity = 1_000_000

    /// `s` cut to at most `max` characters (Unicode scalars, as the collector counts them).
    static func clip(_ s: String, _ max: Int) -> String {
        let scalars = s.unicodeScalars
        guard scalars.count > max else { return s }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: scalars.prefix(max))
        return String(out)
    }

    /// `s` cut to at most `max` UTF-8 bytes, on a scalar boundary.
    static func clipBytes(_ s: String, _ max: Int) -> String {
        guard s.utf8.count > max else { return s }
        var out = String.UnicodeScalarView()
        var bytes = 0
        for u in s.unicodeScalars {
            bytes += UTF8.width(u)
            if bytes > max { break }
            out.append(u)
        }
        return String(out)
    }

    private static let propKey = try! NSRegularExpression(pattern: "^[A-Za-z0-9_.-]{1,64}$")

    /// Props as the collector accepts them: valid keys only, values as strings of at most 256 characters, at most
    /// 30 entries (in key order, so the result is deterministic). Like the web tracker, an invalid prop is dropped
    /// instead of failing the event.
    static func cleanProps(_ props: [String: String?]?) -> [String: JSON]? {
        guard let props else { return nil }
        var out: [String: JSON] = [:]
        for key in props.keys.sorted() {
            guard out.count < Self.props, let value = props[key] ?? nil, matches(propKey, key) else { continue }
            out[key] = .string(clip(value, propValue))
        }
        return out.isEmpty ? nil : out
    }

    static func isPropKey(_ key: String) -> Bool { matches(propKey, key) }

    /// `url` without an `adnek_xd` query parameter and, with `vid`, with `adnek_xd=<vid>.<unix seconds in base 36>`:
    /// the web tracker's cross-domain hand-off, which it accepts for 2 minutes. A URL that is not http(s) comes back
    /// as is.
    static func crossDomainURL(_ url: URL, vid: String?, now: Date) -> URL {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              var c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return url }
        var items = (c.percentEncodedQueryItems ?? []).filter { $0.name != "adnek_xd" }
        if let vid {
            items.append(URLQueryItem(name: "adnek_xd", value: "\(vid).\(String(Int64(now.timeIntervalSince1970), radix: 36))"))
        }
        c.percentEncodedQueryItems = items.isEmpty ? nil : items
        return c.url ?? url
    }

    private static let slugJunk = try! NSRegularExpression(pattern: "[^\\p{L}\\p{N}._-]+")

    /// A screen path from a screen name or path: lower case, segments separated by `/`, characters other than
    /// letters, digits, `.`, `_` and `-` become `-`. `"/Products/Detail"` → `products/detail`, `"Order History"` →
    /// `order-history`.
    static func slugPath(_ name: String) -> String {
        name.lowercased()
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { replace(slugJunk, in: String($0), with: "-").trimmingCharacters(in: CharacterSet(charactersIn: "-")) }
            .filter { !$0.isEmpty }
            .joined(separator: "/")
    }

    private static let email = try! NSRegularExpression(pattern: "[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9.-]{1,253}\\.[A-Za-z]{2,63}") // bounded: linear on long input
    // Digit runs of 7+ (phone, card, account numbers). Not after `0x` or `+ `: addresses and offsets in stack
    // traces (`Shop + 1234567`) are needed for symbolication.
    private static let digits = try! NSRegularExpression(pattern: "(?<!0x)(?<!\\+ )\\b\\d{7,}\\b")

    /// `s` with e-mail addresses and long digit runs replaced. The collector scrubs as well; this keeps them off the
    /// wire and off the device's queue.
    static func scrub(_ s: String) -> String {
        replace(digits, in: replace(email, in: s, with: "<email>"), with: "<num>")
    }

    static func isHTTPURL(_ url: URL) -> Bool {
        let s = url.absoluteString
        return s.utf8.count <= Self.url && ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            && !(url.host ?? "").isEmpty
    }

    /// A valid amount: finite, 0 to 10^12.
    static func isMoney(_ v: Double) -> Bool { v.isFinite && v >= 0 && v <= money }

    static func isCurrency(_ s: String) -> Bool {
        s.count == 3 && s.unicodeScalars.allSatisfy { $0.value >= 65 && $0.value <= 90 }
    }

    /// A random UUID v4 in canonical lower-case form (`UUID()` is cryptographically random).
    static func uuid4() -> String { UUID().uuidString.lowercased() }

    /// 16 random lower-case hex characters (the visitor id format).
    static func randomHex() -> String {
        var g = SystemRandomNumberGenerator()
        return String(format: "%016llx", g.next() as UInt64)
    }

    private static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    private static func replace(_ re: NSRegularExpression, in s: String, with template: String) -> String {
        re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }
}
