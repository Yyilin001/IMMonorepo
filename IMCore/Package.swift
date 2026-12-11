// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "IMCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v15),
    ],
    products: [
        .library(name: "IMCore", targets: ["IMCore"]),
        .library(name: "IMCoreIdentifiers", targets: ["IMCoreIdentifiers"]),
        .library(name: "IMRealtimeProtocol", targets: ["IMRealtimeProtocol"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", "3.9.0"..<"6.0.0"),
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.29.0"),
    ],
    targets: [
        .target(name: "IMCoreIdentifiers"),
        .target(
            name: "IMCore",
            dependencies: [
                "IMCoreIdentifiers",
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        .target(name: "IMRealtimeProtocol", dependencies: ["IMCore", .product(name: "SwiftProtobuf", package: "swift-protobuf")]),
        .testTarget(name: "IMCoreTests", dependencies: ["IMCore", "IMRealtimeProtocol", .product(name: "SwiftProtobuf", package: "swift-protobuf")]),
    ]
)
