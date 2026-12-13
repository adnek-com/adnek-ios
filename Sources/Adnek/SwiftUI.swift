#if canImport(SwiftUI)
import SwiftUI

extension View {
    /// Tracks a screen view each time this view appears (`Adnek.trackScreen(_:path:)`).
    ///
    /// ```swift
    /// CartView().adnekScreen("Cart")
    /// ```
    public func adnekScreen(_ name: String, path: String? = nil) -> some View {
        onAppear { Adnek.trackScreen(name, path: path) }
    }
}
#endif
