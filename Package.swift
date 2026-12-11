// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Backhop",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "BackhopCore", targets: ["BackhopCore"]),
        .executable(name: "Backhop", targets: ["Backhop"])
    ],
    targets: [
        .target(
            name: "BackhopCore",
            path: "Sources/BackhopCore"
        ),
        .executableTarget(
            name: "Backhop",
            dependencies: ["BackhopCore"],
            path: "Sources/Backhop"
        ),
        .testTarget(
            name: "BackhopTests",
            dependencies: ["BackhopCore"],
            path: "Tests/BackhopTests"
        )
    ]
)
