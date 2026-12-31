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
    dependencies: [
        .package(url: "https://github.com/414141x0/swift-parallel.git", .upToNextMinor(from: "0.2.1")),
        .package(url: "https://github.com/414141x0/swift-sync.git", .upToNextMinor(from: "0.2.1")),
        .package(url: "https://github.com/414141x0/swift-simd.git", .upToNextMinor(from: "0.6.0")),
    ],
    targets: [
        .target(name: "MediaBits", swiftSettings: settings),
        .target(name: "Movies", dependencies: ["MediaBits"], swiftSettings: settings),
        .target(name: "Film", dependencies: ["MediaBits", "Movies", .product(name: "Sync", package: "swift-sync"), .product(name: "Parallel", package: "swift-parallel"), .product(name: "SIMDKit", package: "swift-simd")], swiftSettings: settings),
        .target(name: "Sound", dependencies: ["MediaBits", "Movies", .product(name: "Parallel", package: "swift-parallel"), .product(name: "SIMDKit", package: "swift-simd")], swiftSettings: settings),
        .testTarget(name: "MediaTests", dependencies: ["Sound", "Movies", "Film", .product(name: "SIMDKit", package: "swift-simd")], resources: [.copy("Files")], swiftSettings: settings),
    ]
)
