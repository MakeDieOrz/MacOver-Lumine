// swift-tools-version: 6.0
// Apache-2.0 — MacOver-Lumine offline numerical parity evaluation harness (ML-ADR-0007).

import PackageDescription

let package = Package(
    name: "LumineEval",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "LumineEvalMetrics", targets: ["LumineEvalMetrics"]),
        .executable(name: "lumine-eval", targets: ["lumine-eval"]),
    ],
    targets: [
        .target(
            name: "LumineEvalMetrics"
        ),
        .executableTarget(
            name: "lumine-eval",
            dependencies: ["LumineEvalMetrics"]
        ),
        .testTarget(
            name: "LumineEvalMetricsTests",
            dependencies: ["LumineEvalMetrics"]
        ),
    ]
)
