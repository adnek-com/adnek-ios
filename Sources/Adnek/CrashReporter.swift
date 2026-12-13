import Foundation
#if canImport(Darwin)
import Darwin
import MachO
#elseif canImport(Glibc)
import Glibc
#endif

// Crash capture. A crashing process cannot safely send anything, so the handlers only write a small text file; the
// next launch turns it into a fatal `exception` event and deletes it. Format (one item per line):
//
//     type <exception name or signal name>
//     ts <Unix seconds>
//     version <app version>       (of the crashed launch)
//     build <app build>
//     message <reason>            (exceptions only)
//     stack
//     <frame lines>
//
// Uncaught Objective-C exceptions (NSSetUncaughtExceptionHandler) run in a normal context and write the reason and
// the symbolicated call stack. Fatal signals (SIGSEGV, SIGBUS, SIGILL, SIGTRAP — Swift runtime traps such as a
// force-unwrapped nil —, SIGABRT, SIGFPE) run in an async-signal context: the handler only reads memory prepared at
// install time and calls open/write/close. It writes the faulting address and a frame-pointer walk, each frame as
// `<n> <image> 0x<offset in image>` (offsets need the build's dSYM to symbolicate), then restores the previous
// handlers and returns, so the signal repeats and reaches another crash reporter or the system's.
//
// Limits: no crash message for Swift runtime traps; a leaf function's caller may be missing; images loaded after
// start are shown as `?`; a crash inside the handler (corrupt stack) leaves a file with type and time only;
// crashes while a debugger is attached are caught by the debugger; out-of-memory kills and watchdog terminations
// (SIGKILL) cannot be caught by any in-process reporter.

/// A crash of an earlier launch, read from the crash file.
struct CrashReport: Equatable {
    let type: String
    let message: String
    let stack: String
    /// Unix ms.
    let ts: Int64
    /// App version and build of the crashed launch (empty in files of older SDK versions).
    var version = ""
    var build = ""

    /// Reads and deletes the crash file.
    static func take(from url: URL?) -> CrashReport? {
        guard let url, case .data(let data) = Storage.read(url) else { return nil }
        try? FileManager.default.removeItem(at: url)
        return parse(String(decoding: data, as: UTF8.self))
    }

    static func parse(_ text: String) -> CrashReport? {
        var type = "", message = "", version = "", build = "", ts: Int64 = 0
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)[...]
        while let line = lines.popFirst(), line != "stack" {
            if line.hasPrefix("type ") { type = String(line.dropFirst(5)) }
            if line.hasPrefix("ts ") { ts = Int64(line.dropFirst(3)) ?? 0 }
            if line.hasPrefix("message ") { message = String(line.dropFirst(8)) }
            if line.hasPrefix("version ") { version = String(line.dropFirst(8)) }
            if line.hasPrefix("build ") { build = String(line.dropFirst(6)) }
        }
        guard !type.isEmpty, ts > 0 else { return nil }
        let stack = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if message.isEmpty, type.hasPrefix("SIG") { message = "fatal signal \(type)" }
        return CrashReport(type: type, message: message, stack: stack, ts: ts * 1000, version: version, build: build)
    }
}

/// Everything the signal handler touches, allocated once at install and never freed.
struct CrashState {
    var path: UnsafeMutablePointer<CChar>?
    /// `version …\nbuild …\n`, written after the time.
    var header: UnsafeMutablePointer<CChar>?
    var written: Int32 = 0
    var scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 32)
    var frames = UnsafeMutablePointer<UInt>.allocate(capacity: CrashReporter.maxFrames)
    var images = UnsafeMutablePointer<ImageRange>.allocate(capacity: CrashReporter.maxImages)
    var imageCount = 0
}

struct ImageRange {
    var start: UInt
    var end: UInt
    var name: UnsafePointer<CChar>?
}

nonisolated(unsafe) let crashState: UnsafeMutablePointer<CrashState> = {
    let p = UnsafeMutablePointer<CrashState>.allocate(capacity: 1)
    p.initialize(to: CrashState())
    return p
}()

enum CrashReporter {
    static let maxFrames = 64
    static let maxImages = 2048
    private static let installed = Locked(false)

    /// Installs the handlers once; later calls do nothing.
    static func install(file: URL?, version: String, build: String) {
        guard let file, installed.withLock({ i in defer { i = true }; return !i }) else { return }
        prepare(path: file.path, version: version, build: build)
        #if canImport(Darwin)
        snapshotImages()
        installSignalHandlers()
        installExceptionHandler()
        #endif
    }

    /// Sets the crash file path (also used by tests).
    static func prepare(path: String, version: String = "", build: String = "") {
        func line(_ s: String) -> String { s.replacingOccurrences(of: "\n", with: " ") }
        crashState.pointee.path = strdup(path)
        crashState.pointee.header = strdup("version \(line(version))\nbuild \(line(build))\n")
        crashState.pointee.written = 0
    }
}

// MARK: - Async-signal-safe writer (portable: libc only)

/// Writes the crash file for `signal` with `count` frame addresses. No allocation, no locks, no Swift runtime
/// calls that could take one: only open/write/close and memory prepared by `CrashReporter.prepare`.
func writeSignalReport(signal: Int32, frames: UnsafePointer<UInt>, count: Int, time: Int) {
    guard let path = crashState.pointee.path else { return }
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    guard fd >= 0 else { return }
    put(fd, "type ")
    put(fd, signalName(signal))
    put(fd, "\nts ")
    putNumber(fd, UInt(bitPattern: time), radix: 10)
    put(fd, "\n")
    if let header = crashState.pointee.header { _ = write(fd, header, strlen(header)) }
    put(fd, "stack\n")
    var i = 0
    while i < count {
        let address = frames[i]
        putNumber(fd, UInt(i), radix: 10)
        if let image = imageContaining(address) {
            put(fd, " ")
            putBasename(fd, image.name)
            put(fd, " 0x")
            putNumber(fd, address &- image.start, radix: 16)
        } else {
            put(fd, " ? 0x")
            putNumber(fd, address, radix: 16)
        }
        put(fd, "\n")
        i += 1
    }
    close(fd)
}

private func signalName(_ signal: Int32) -> StaticString {
    switch signal {
    case SIGABRT: return "SIGABRT"
    case SIGBUS: return "SIGBUS"
    case SIGFPE: return "SIGFPE"
    case SIGILL: return "SIGILL"
    case SIGSEGV: return "SIGSEGV"
    case SIGTRAP: return "SIGTRAP"
    default: return "SIGNAL"
    }
}

private func imageContaining(_ address: UInt) -> ImageRange? {
    let s = crashState.pointee
    var i = 0
    while i < s.imageCount {
        let image = s.images[i]
        if address >= image.start && address < image.end { return image }
        i += 1
    }
    return nil
}

private func put(_ fd: Int32, _ s: StaticString) {
    _ = write(fd, s.utf8Start, s.utf8CodeUnitCount)
}

private func putBasename(_ fd: Int32, _ name: UnsafePointer<CChar>?) {
    guard let name else { return put(fd, "?") }
    var start = 0, i = 0
    while name[i] != 0 {
        if name[i] == 47 { start = i + 1 } // '/'
        i += 1
    }
    if i > start { _ = write(fd, name + start, i - start) } else { put(fd, "?") }
}

private func putNumber(_ fd: Int32, _ value: UInt, radix: UInt) {
    let buf = crashState.pointee.scratch
    var v = value, n = 0
    repeat {
        let d = UInt8(truncatingIfNeeded: v % radix)
        buf[31 - n] = d < 10 ? 48 + d : 87 + d // 0-9, a-f
        v /= radix
        n += 1
    } while v > 0 && n < 32
    _ = write(fd, buf + (32 - n), n)
}

// MARK: - Darwin: images, signals, exceptions

#if canImport(Darwin)
private let crashSignals: [Int32] = [SIGABRT, SIGBUS, SIGFPE, SIGILL, SIGSEGV, SIGTRAP]
nonisolated(unsafe) private let signalList = UnsafeMutablePointer<Int32>.allocate(capacity: 6)
nonisolated(unsafe) private let previousActions = UnsafeMutablePointer<sigaction>.allocate(capacity: 6)
nonisolated(unsafe) private var previousExceptionHandler: (@convention(c) (NSException) -> Void)?

#if arch(arm64)
// Strips pointer-authentication bits from return addresses saved by arm64e system code.
#if os(macOS)
private let addressMask: UInt = 0x0000_7FFF_FFFF_FFFF
#else
private let addressMask: UInt = 0x0000_000F_FFFF_FFFF
#endif
#else
private let addressMask: UInt = .max
#endif

extension CrashReporter {
    /// Address ranges of the images loaded now (the app, its frameworks, system libraries), so frames can be
    /// written as image + offset without calling dyld in the handler.
    fileprivate static func snapshotImages() {
        let s = crashState
        var n = 0
        let count = Int(_dyld_image_count())
        for i in 0..<count where n < maxImages {
            guard let header = _dyld_get_image_header(UInt32(i)) else { continue }
            let start = UInt(bitPattern: header)
            let size = textSize(UnsafeRawPointer(header))
            guard size > 0 else { continue }
            s.pointee.images[n] = ImageRange(start: start, end: start &+ size, name: _dyld_get_image_name(UInt32(i)))
            n += 1
        }
        s.pointee.imageCount = n
    }

    /// Size of the image's `__TEXT` segment (code), from its Mach-O load commands.
    private static func textSize(_ header: UnsafeRawPointer) -> UInt {
        let mh = header.loadUnaligned(as: mach_header_64.self)
        guard mh.magic == 0xFEED_FACF else { return 0 } // MH_MAGIC_64
        var cmd = header + MemoryLayout<mach_header_64>.size
        for _ in 0..<mh.ncmds {
            let lc = cmd.loadUnaligned(as: load_command.self)
            if lc.cmd == 0x19 { // LC_SEGMENT_64
                let seg = cmd.loadUnaligned(as: segment_command_64.self)
                let isText = withUnsafeBytes(of: seg.segname) { $0.starts(with: "__TEXT".utf8) && $0[6] == 0 }
                if isText { return UInt(seg.vmsize) }
            }
            cmd += Int(lc.cmdsize)
        }
        return 0
    }

    fileprivate static func installSignalHandlers() {
        // An alternate stack for the installing (main) thread, so a stack overflow can still be reported.
        let size = 64 * 1024
        var stack = stack_t()
        stack.ss_sp = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        stack.ss_size = size
        sigaltstack(&stack, nil)

        for (i, sig) in crashSignals.enumerated() {
            signalList[i] = sig
            var action = sigaction()
            action.__sigaction_u = __sigaction_u(__sa_sigaction: onSignal)
            action.sa_flags = SA_SIGINFO | SA_ONSTACK
            sigaction(sig, &action, previousActions + i)
        }
    }

    fileprivate static func installExceptionHandler() {
        previousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in CrashReporter.onException(exception) }
    }

    /// Normal (not signal) context: Foundation may be used. The abort that follows raises SIGABRT, which then
    /// finds the report written and leaves it.
    private static func onException(_ exception: NSException) {
        let s = crashState
        if s.pointee.written == 0, let path = s.pointee.path {
            s.pointee.written = 1
            let reason = (exception.reason ?? "").replacingOccurrences(of: "\n", with: " ")
            let header = s.pointee.header.map { String(cString: $0) } ?? ""
            let text = "type \(exception.name.rawValue)\nts \(Int(Date().timeIntervalSince1970))\n\(header)message \(reason)\nstack\n"
                + exception.callStackSymbols.joined(separator: "\n") + "\n"
            try? Data(text.utf8).write(to: URL(fileURLWithPath: String(cString: path)))
        }
        previousExceptionHandler?(exception)
    }
}

private func onSignal(_ sig: Int32, _ info: UnsafeMutablePointer<siginfo_t>?, _ context: UnsafeMutableRawPointer?) {
    let s = crashState
    if s.pointee.written == 0 {
        s.pointee.written = 1
        // Type and time first: if the stack walk faults (corrupt stack), that much is on disk.
        let t = time(nil)
        writeSignalReport(signal: sig, frames: s.pointee.frames, count: 0, time: t)
        let n = collectFrames(context, into: s.pointee.frames, capacity: CrashReporter.maxFrames)
        writeSignalReport(signal: sig, frames: s.pointee.frames, count: n, time: t)
    }
    // Restore the previous handlers and return: the faulting instruction runs again (abort raises again) and the
    // signal reaches the previous handler or the default action, which ends the process.
    var i = 0
    while i < 6 {
        sigaction(signalList[i], previousActions + i, nil)
        i += 1
    }
}

/// The faulting address, then a walk along the saved frame pointers (frame record: previous fp, return address).
private func collectFrames(_ context: UnsafeMutableRawPointer?, into frames: UnsafeMutablePointer<UInt>, capacity: Int) -> Int {
    guard let mc = context?.assumingMemoryBound(to: ucontext_t.self).pointee.uc_mcontext else { return 0 }
    #if arch(arm64)
    let pc = UInt(mc.pointee.__ss.__pc)
    var fp = UInt(mc.pointee.__ss.__fp)
    #elseif arch(x86_64)
    let pc = UInt(mc.pointee.__ss.__rip)
    var fp = UInt(mc.pointee.__ss.__rbp)
    #else
    return 0
    #endif
    var n = 0
    frames[n] = pc
    n += 1
    while n < capacity, fp != 0, fp & 7 == 0, let record = UnsafePointer<UInt>(bitPattern: fp) {
        let next = record[0]
        let ret = record[1] & addressMask
        if ret == 0 { break }
        frames[n] = ret
        n += 1
        if next <= fp { break } // the stack grows down: frames must move up
        fp = next
    }
    return n
}
#endif
