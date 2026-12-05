// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "IMCompression",
    platforms: [.iOS(.v17), .macOS(.v15)],
    products: [
        .library(name: "IMCompression", targets: ["IMCompression"]),
    ],
    targets: [
        .systemLibrary(
            name: "CZlib",
            pkgConfig: "zlib",
            providers: [
                .apt(["zlib1g-dev"]),
                .brew(["zlib"]),
            ]
        ),
        .target(name: "IMCompression", dependencies: ["CZlib"]),
        .testTarget(name: "IMCompressionTests", dependencies: ["IMCompression"]),
    ]
)
