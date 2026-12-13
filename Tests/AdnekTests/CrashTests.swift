import Foundation
import XCTest
@testable import Adnek
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class CrashTests: XCTestCase {
    func testParsesExceptionAndSignalReports() {
        let exception = CrashReport.parse("type NSInvalidArgumentException\nts 1700000000\nmessage bad selector\nstack\n0 CoreFoundation 0x1\n1 Shop 0x2\n")
        XCTAssertEqual(exception, CrashReport(type: "NSInvalidArgumentException", message: "bad selector", stack: "0 CoreFoundation 0x1\n1 Shop 0x2", ts: 1_700_000_000_000))
        XCTAssertEqual(CrashReport.parse("type SIGTRAP\nts 5\nstack\n")?.message, "fatal signal SIGTRAP")
        XCTAssertNil(CrashReport.parse("type SIGSEGV\n"), "cut off before the time: ignored")
        XCTAssertNil(CrashReport.parse(""))
    }

    func testSignalWriterProducesAReadableReport() throws {
        let file = tempDir().appendingPathComponent("crash.txt")
        CrashReporter.prepare(path: file.path, version: "1.2", build: "7")
        let frames = UnsafeMutablePointer<UInt>.allocate(capacity: 2)
        defer { frames.deallocate() }
        frames[0] = 0x1_0000_1a2b
        frames[1] = 0xff
        writeSignalReport(signal: SIGSEGV, frames: frames, count: 2, time: 1_700_000_123)
        let report = try XCTUnwrap(CrashReport.take(from: file))
        XCTAssertEqual(report.type, "SIGSEGV")
        XCTAssertEqual(report.ts, 1_700_000_123_000)
        XCTAssertEqual(report.version, "1.2")
        XCTAssertEqual(report.build, "7")
        // No image table in tests: raw addresses.
        XCTAssertEqual(report.stack, "0 ? 0x100001a2b\n1 ? 0xff")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "taken once")
    }
}
