// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "tfplanview",
    platforms: [
        .macOS(.v13)
    ],
    targets: [
        .executableTarget(
            name: "tfplanview",
            path: "Sources/tfplanview",
            // Language mode 5 keeps the AppKit/SwiftUI bridge free of strict-concurrency friction.
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
