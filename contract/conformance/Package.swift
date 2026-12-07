// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LumineConformance",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "LumineConformanceCore",
            targets: ["LumineConformanceCore"]
        ),
        .executable(
            name: "lumine-conformance",
            targets: ["lumine-conformance"]
        ),
    ],
    targets: [
        .target(
            name: "LumineConformanceCore",
            path: "Sources/LumineConformanceCore"
        ),
        .executableTarget(
            name: "lumine-conformance",
            dependencies: ["LumineConformanceCore"],
            path: "Sources/lumine-conformance"
        ),
        .testTarget(
            name: "LumineConformanceTests",
            dependencies: ["LumineConformanceCore"],
            path: "Tests/LumineConformanceTests"
        ),
    ]
)
