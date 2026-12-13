// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Adnek",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "Adnek", targets: ["Adnek"]),
    ],
    targets: [
        .target(
            name: "Adnek",
            resources: [.copy("PrivacyInfo.xcprivacy")]
        ),
        .testTarget(name: "AdnekTests", dependencies: ["Adnek"]),
    ],
    // Swift 6 language mode (complete concurrency checking) where the toolchain has it, Swift 5 on older ones.
    swiftLanguageVersions: [.version("6"), .v5]
)
