#if canImport(SwiftUI)
import SwiftUI

extension View {
    /// Tracks a screen view each time this view appears (`Adnek.trackScreen(_:path:)`); the same screen appearing
    /// again within a second (a repeated `onAppear`) is counted once.
    ///
    /// ```swift
    /// CartView().adnekScreen("Cart")
    /// ```
    public func adnekScreen(_ name: String, path: String? = nil) -> some View {
        onAppear { Adnek.with { $0.trackScreen(name, path: path, dedupe: true) } }
    }
}
#endif
