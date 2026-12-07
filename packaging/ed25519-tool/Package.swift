// swift-tools-version: 6.0
// Apache-2.0 — MacOver-Lumine ad-hoc packaging & Ed25519 trust-chain CLI (ML-ADR-0004).

import PackageDescription

let package = Package(
    name: "ed25519-tool",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "Ed25519ToolCore", targets: ["Ed25519ToolCore"]),
        .executable(name: "ed25519-tool", targets: ["ed25519-tool"]),
    ],
    targets: [
        .target(
            name: "Ed25519ToolCore"
        ),
        .executableTarget(
            name: "ed25519-tool",
            dependencies: ["Ed25519ToolCore"]
        ),
        .testTarget(
            name: "Ed25519ToolTests",
            dependencies: ["Ed25519ToolCore"]
        ),
    ]
)
