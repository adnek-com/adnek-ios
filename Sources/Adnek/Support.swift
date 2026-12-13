import Foundation
#if canImport(os)
import os
#endif

/// A JSON value. Events are built from it and encoded once, when queued.
enum JSON: Encodable, Sendable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([JSON])
    case object([String: JSON])

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    /// Compact JSON text (slashes unescaped, so URLs stay readable and short).
    var text: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        // Encoding cannot fail: every case is a plain value, and doubles are checked to be finite before.
        let data = (try? encoder.encode(self)) ?? Data("null".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

/// A value guarded by a lock. All mutable state of the SDK lives in one of these.
final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()

    init(_ value: Value) { self.value = value }

    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

/// Debug output (`AdnekConfig.debug`) and misuse warnings (always: they are bugs in the calling code). Uses the
/// unified logging system, subsystem `com.adnek.sdk`, where available; debug output is private there (it holds event
/// bodies and user ids: shown in Xcode's console, redacted in Console without a debugger).
struct Log: Sendable {
    let enabled: Bool

    #if canImport(os)
    private static let logger = Logger(subsystem: "com.adnek.sdk", category: "adnek")
    #endif

    func debug(_ message: @autoclosure () -> String) {
        guard enabled else { return }
        let m = message()
        #if canImport(os)
        Self.logger.debug("\(m, privacy: .private)")
        #else
        FileHandle.standardError.write(Data("adnek: \(m)\n".utf8))
        #endif
    }

    static func warn(_ message: String) {
        #if canImport(os)
        logger.warning("\(message, privacy: .public)")
        #else
        FileHandle.standardError.write(Data("adnek warning: \(message)\n".utf8))
        #endif
    }
}
