// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "RankedSortedMap",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "RankedSortedMap", targets: ["RankedSortedMap"]),
        .library(name: "RankedSortedMapSwiftUI", targets: ["RankedSortedMapSwiftUI"]),
    ],
    targets: [
        .target(name: "RankedSortedMap"),
        .target(
            name: "RankedSortedMapSwiftUI",
            dependencies: ["RankedSortedMap"]
        ),
        .testTarget(
            name: "RankedSortedMapTests",
            dependencies: ["RankedSortedMap", "RankedSortedMapSwiftUI"]
        ),
    ]
)
