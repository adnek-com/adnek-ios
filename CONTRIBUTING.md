# Contributing

Issues and pull requests are welcome.

1. Make your change with a test (`Tests/AdnekTests`).
2. Before you push: `swift build` with no warnings and `swift test`. Without a Mac, the core runs on Linux:
   `docker run --rm -v "$PWD:/pkg" -w /pkg swift:6.0 swift test`. CI also builds and tests for the iOS simulator.

Keep the package lean: no third-party dependencies, no method swizzling, nothing that identifies or fingerprints
users (no IDFA, no IDFV). Keep platform code (`UIKit`, `AppKit`, `SwiftUI`, signal handling) behind `#if canImport`
so the core still builds on Linux. If you use a new required reason API, declare it in
`Sources/Adnek/PrivacyInfo.xcprivacy`. The wire format follows the adnek collector (`POST /api/event`, protocol
v1); changes to it start in the main adnek repository.

By contributing you agree that your contribution is licensed under the MIT licence of this repository.
