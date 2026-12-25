// swift-tools-version: 6.1
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "Mudmouth",
    defaultLocalization: "ja",
    platforms: [.iOS(.v17)],
    products: [
        // Products define the executables and libraries a package produces, making them visible to other packages.
        .library(
            name: "Mudmouth",
            targets: ["Mudmouth"],
        ),
        // Pure NIO transport seam. It has no UIKit/SwiftData dependency so host tests can build it alone.
        .library(
            name: "MudmouthHTTPHooks",
            targets: ["MudmouthHTTPHooks"],
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.12.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.101.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.37.2"),
        .package(url: "https://github.com/apple/swift-collections.git", from: "1.2.0"),
        .package(url: "https://github.com/qtmleap/SwiftyLogger.git", exact: "2.1.1"),
        .package(url: "https://github.com/kishikawakatsumi/KeychainAccess.git", from: "4.2.2"),
        .package(url: "https://github.com/stleamist/BetterSafariView.git", from: "2.4.2"),
        .package(url: "https://github.com/1024jp/GzipSwift.git", from: "6.1.0"),
    ],
    targets: [
        // Targets are the basic building blocks of a package, defining a module or a test suite.
        // Targets can depend on other targets in this package and products from dependencies.
        .target(
            name: "MudmouthHTTPHooks",
            dependencies: [
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
            ],
            swiftSettings: [
                // Handler state is confined to one NIO event loop, which Swift 6 checking cannot express.
                .swiftLanguageMode(.v5),
            ],
        ),
        .target(
            name: "Mudmouth",
            dependencies: [
                "MudmouthHTTPHooks",
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOTLS", package: "swift-nio"),
                .product(name: "SwiftyLogger", package: "SwiftyLogger"),
                .product(name: "DequeModule", package: "swift-collections"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "KeychainAccess", package: "KeychainAccess"),
                .product(name: "BetterSafariView", package: "BetterSafariView"),
            ],
        ),
        .testTarget(
            name: "MudmouthTests",
            dependencies: [
                "Mudmouth",
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "Gzip", package: "GzipSwift"),
            ],
        ),
    ],
)
