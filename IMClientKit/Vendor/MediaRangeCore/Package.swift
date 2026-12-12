// swift-tools-version: 6.3
import PackageDescription

// Standalone snapshot of the HttpProxy repository's MediaRangeCore product.
// Source files are synchronized by scripts/sync_media_range_core.py.
let package = Package(
    name: "MediaRangeCore",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [.library(name: "MediaRangeCore", targets: ["MediaRangeCore"])],
    targets: [
        .target(name: "MediaRangeCore"),
        .testTarget(name: "MediaRangeCoreTests", dependencies: ["MediaRangeCore"])
    ]
)
