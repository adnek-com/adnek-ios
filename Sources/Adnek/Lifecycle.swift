import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
#endif
#if canImport(Network)
import Network
#endif

/// When the queue is sent: every 30 seconds, when the app goes to the background, and when the network comes back.
/// No method swizzling, no private API.
enum Lifecycle {
    @MainActor
    static func observe(_ tracker: Tracker) {
        // What earlier launches left queued (read off the main thread); the install or update event waits.
        if !tracker.dryRun { Task.detached(priority: .utility) { await tracker.dispatcher.flush() } }

        Task.detached(priority: .utility) {
            while true {
                try? await Task.sleep(nanoseconds: UInt64(Tracker.flushInterval * 1_000_000_000))
                tracker.tick()
            }
        }

        let center = NotificationCenter.default
        #if canImport(UIKit) && !os(watchOS)
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in
            background(tracker)
        }
        // Launched before the first unlock after a reboot: the stored state becomes readable now.
        center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: nil) { _ in
            tracker.retryLoad()
        }
        center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            tracker.releaseLaunch()
            tracker.store.persistNow()
        }
        #elseif canImport(AppKit)
        center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: nil) { _ in
            background(tracker)
        }
        center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            tracker.releaseLaunch()
            tracker.store.persistNow()
        }
        #endif

        #if canImport(Network)
        let monitor = NWPathMonitor()
        let wasOffline = Locked(false)
        monitor.pathUpdateHandler = { path in
            _ = monitor // keeps the monitor alive for the life of the process
            let online = path.status == .satisfied
            let type = !online ? "offline"
                : path.usesInterfaceType(.wifi) ? "wifi"
                : path.usesInterfaceType(.cellular) ? "cellular"
                : path.usesInterfaceType(.wiredEthernet) ? "ethernet" : "other"
            tracker.networkType.withLock { $0 = type }
            let reconnected = wasOffline.withLock { offline -> Bool in
                defer { offline = !online }
                return offline && online
            }
            if reconnected, !tracker.dryRun { Task { await tracker.dispatcher.flush(force: true) } }
        }
        monitor.start(queue: DispatchQueue(label: "com.adnek.sdk.network", qos: .utility))
        #endif
    }

    /// Persists the queue and sends it, asking the system for time to finish (works in app extensions too).
    private static func background(_ tracker: Tracker) {
        tracker.releaseLaunch()
        tracker.store.persistNow()
        guard !tracker.dryRun else { return }
        #if os(macOS)
        // A Mac app keeps running when it resigns active (and the API below is unavailable there).
        Task { await tracker.dispatcher.flush() }
        #elseif canImport(Darwin)
        ProcessInfo.processInfo.performExpiringActivity(withReason: "adnek: send queued events") { expired in
            guard !expired else { return } // the queue is persisted; it is sent on the next launch
            let done = DispatchSemaphore(value: 0)
            Task {
                await tracker.dispatcher.flush()
                done.signal()
            }
            _ = done.wait(timeout: .now() + 25)
        }
        #endif
    }
}
