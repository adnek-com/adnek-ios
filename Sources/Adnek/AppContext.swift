import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
#endif

/// Version of this SDK (kept equal to the CHANGELOG by a test).
let sdkVersion = "0.1.1"

/// What the SDK reports about the app and the device: no identifiers, nothing that fingerprints a device beyond
/// what a browser user agent carries.
struct AppContext: Sendable, Equatable {
    var appID: String
    var version = ""
    var build = ""
    var platform = ""
    var os = ""
    var osVersion = ""
    var device = ""
    var deviceType = ""
    /// Logical screen size (`390x844`) and preferred language (`de-DE`).
    var screen = ""
    var lang = ""

    /// The `app` object of every event (empty values left out).
    var app: [String: JSON] {
        var out: [String: JSON] = [:]
        for (key, value, max) in [
            ("version", version, 32), ("build", build, 32), ("platform", platform, 32), ("os", os, 32),
            ("os_version", osVersion, 32), ("device", device, 64), ("device_type", deviceType, 32),
            ("sdk", "ios/\(sdkVersion)", 32),
        ] where !value.isEmpty {
            out[key] = .string(Limits.clip(value, max))
        }
        return out
    }

    /// `adnek-ios/0.1.1 (iOS 18.1; iPhone15,2) com.example.app/1.2.0`, printable ASCII only. The collector's bot
    /// filter never drops agents starting with `adnek-`.
    var userAgent: String {
        func ascii(_ s: String) -> String {
            String(String.UnicodeScalarView(s.unicodeScalars.filter { $0.value >= 0x20 && $0.value <= 0x7E && $0 != "(" && $0 != ")" }))
                .trimmingCharacters(in: .whitespaces)
        }
        let inner = [ascii("\(os) \(osVersion)"), ascii(device)].filter { !$0.isEmpty }.joined(separator: "; ")
        return "adnek-ios/\(sdkVersion)\(inner.isEmpty ? "" : " (\(inner))") \(ascii(appID))/\(ascii(version))"
    }

    /// Reads the context of the running app. Never fails: what cannot be read stays empty.
    @MainActor
    static func current(appID: String?) -> AppContext {
        let info = Bundle.main.infoDictionary ?? [:]
        var id = (appID ?? Bundle.main.bundleIdentifier ?? "app").lowercased()
        // An app extension counts as its app: `com.example.shop.widget` → `com.example.shop`.
        if appID == nil, Bundle.main.bundlePath.hasSuffix(".appex"), let dot = id.lastIndex(of: ".") { id = String(id[..<dot]) }
        var ctx = AppContext(appID: id.isEmpty ? "app" : id)
        ctx.version = info["CFBundleShortVersionString"] as? String ?? ""
        ctx.build = info["CFBundleVersion"] as? String ?? ""
        ctx.lang = Limits.clip(Locale.preferredLanguages.first ?? "", 35)
        let v = ProcessInfo.processInfo.operatingSystemVersion
        ctx.osVersion = v.patchVersion == 0 ? "\(v.majorVersion).\(v.minorVersion)" : "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        ctx.device = deviceModel()

        #if canImport(UIKit) && !os(watchOS)
        #if targetEnvironment(macCatalyst)
        (ctx.platform, ctx.os, ctx.deviceType) = ("macos", "macOS", "desktop")
        #else
        let device = UIDevice.current
        ctx.platform = "ios"
        ctx.os = device.systemName // "iOS" or "iPadOS"
        switch device.userInterfaceIdiom {
        case .pad: ctx.deviceType = "tablet"
        case .tv: ctx.deviceType = "tv"
        case .mac: ctx.deviceType = "desktop"
        default: ctx.deviceType = "mobile"
        }
        #endif
        let size = UIScreen.main.bounds.size
        ctx.screen = screenSize(size.width, size.height)
        #elseif os(macOS)
        (ctx.platform, ctx.os, ctx.deviceType) = ("macos", "macOS", "desktop")
        if let size = NSScreen.main?.frame.size { ctx.screen = screenSize(size.width, size.height) }
        #elseif os(Linux)
        (ctx.platform, ctx.os, ctx.deviceType) = ("linux", "Linux", "desktop")
        #endif
        return ctx
    }

    private static func screenSize(_ w: Double, _ h: Double) -> String {
        guard w >= 1, h >= 1, w < 100_000, h < 100_000 else { return "" }
        return "\(Int(w.rounded()))x\(Int(h.rounded()))"
    }

    /// The hardware model (`iPhone15,2`, `Mac14,2`); the simulated model on a simulator.
    private static func deviceModel() -> String {
        #if os(macOS) || targetEnvironment(macCatalyst)
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buf, &size, nil, 0) == 0 else { return "" }
        return String(decoding: buf.prefix { $0 != 0 }, as: UTF8.self)
        #elseif canImport(Darwin)
        if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return sim }
        var u = utsname()
        uname(&u)
        return withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        #else
        return ""
        #endif
    }
}
