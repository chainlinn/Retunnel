// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Retunnel",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "RetunnelCore", targets: ["RetunnelCore"]),
        .executable(name: "Retunnel", targets: ["Retunnel"])
    ],
    targets: [
        .target(
            name: "RetunnelCore",
            path: "Sources/RetunnelCore"
        ),
        .executableTarget(
            name: "Retunnel",
            dependencies: ["RetunnelCore"],
            path: "Sources/Retunnel"
        ),
        .testTarget(
            name: "RetunnelTests",
            dependencies: ["RetunnelCore"],
            path: "Tests/RetunnelTests"
        )
    ]
)
