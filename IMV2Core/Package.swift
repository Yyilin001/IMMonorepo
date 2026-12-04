// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "IMV2Core",
    platforms: [
        .iOS(.v17),
        .macOS(.v15),
    ],
    products: [
        .library(name: "IMV2Core", targets: ["IMV2Core"]),
        .library(name: "IMV2RealtimeProtocol", targets: ["IMV2RealtimeProtocol"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", "3.9.0"..<"6.0.0"),
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.29.0"),
    ],
    targets: [
        .target(
            name: "IMV2Core",
            dependencies: [.product(name: "Crypto", package: "swift-crypto")]
        ),
        .target(name: "IMV2RealtimeProtocol", dependencies: ["IMV2Core", .product(name: "SwiftProtobuf", package: "swift-protobuf")]),
        .testTarget(name: "IMV2CoreTests", dependencies: ["IMV2Core"]),
    ]
)
