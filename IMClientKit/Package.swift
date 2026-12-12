// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "IMClientKit",
    platforms: [.iOS(.v17), .macOS(.v15)],
    products: [
        .library(name: "IMClientKit", targets: ["IMClientKit"]),
        .library(name: "IMClientRuntime", targets: ["IMClientRuntime"]),
        .library(name: "IMClientNetwork", targets: ["IMClientNetwork"]),
        .library(name: "IMNotificationRuntime", targets: ["IMNotificationRuntime"]),
    ],
    dependencies: [
        .package(path: "Vendor/MediaRangeCore"),
        .package(path: "../IMCore"),
        .package(path: "../MessageSubstringSearch"),
        .package(path: "../IMCompression"),
        .package(path: "../RankedSortedMap"),
        .package(url: "https://github.com/groue/GRDB.swift.git", .upToNextMajor(from: "7.10.0")),
        .package(url: "https://github.com/apple/swift-protobuf.git", .upToNextMajor(from: "1.29.0")),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.9.0"),
    ],
    targets: [
        .target(name: "IMClientPlatform", dependencies: [.product(name: "Crypto", package: "swift-crypto")]),
        .target(name: "IMClientNetwork", dependencies: ["IMClientPlatform"]),
        .target(
            name: "IMNotificationRuntime",
            dependencies: [
                "IMClientNetwork",
                "IMClientPlatform",
                .product(name: "IMCoreIdentifiers", package: "IMCore"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        .target(name: "IMClientApple", dependencies: ["IMClientRuntime", "IMClientNetwork", "IMClientPlatform", "IMCore"]),
        .target(name: "IMClientKit", dependencies: ["IMClientRuntime", "IMClientApple", "IMCore", "RankedSortedMap"], path: "Sources/IMClientFacade"),
        .target(
            name: "IMClientRuntime",
            dependencies: [
                .product(name: "MediaRangeCore", package: "MediaRangeCore"),
                "IMNotificationRuntime",
                "IMClientNetwork", "IMClientPlatform",
                "IMCore",
                .product(name: "IMRealtimeProtocol", package: "IMCore"),
                "MessageSubstringSearch",
                "IMCompression",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Sources/IMClientKit"
        ),
        .testTarget(
            name: "IMClientKitTests",
            dependencies: [
                "IMClientKit", "IMClientRuntime", "IMNotificationRuntime", "IMClientNetwork", "IMClientApple",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
    ]
)
