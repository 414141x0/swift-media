// swift-tools-version: 6.4

import PackageDescription

let settings: [SwiftSetting] = [.enableExperimentalFeature("Lifetimes"), .swiftLanguageMode(.v6), .strictMemorySafety()]

let package = Package(
    name: "swift-media",
    platforms: [.macOS("27.0"), .iOS("27.0"), .tvOS("27.0"), .watchOS("27.0"), .visionOS("27.0")],
    products: [
        .library(name: "Sound", targets: ["Sound"]),
        .library(name: "Movies", targets: ["Movies"]),
        .library(name: "Film", targets: ["Film"]),
    ],
    targets: [
        .target(name: "MediaBits", swiftSettings: settings),
        .target(name: "Movies", dependencies: ["MediaBits"], swiftSettings: settings),
        .target(name: "Film", dependencies: ["MediaBits", "Movies"], swiftSettings: settings),
        .target(name: "Sound", dependencies: ["MediaBits", "Movies"], swiftSettings: settings),
        .testTarget(name: "MediaTests", dependencies: ["Sound", "Movies", "Film"], resources: [.copy("Files")], swiftSettings: settings),
    ]
)
