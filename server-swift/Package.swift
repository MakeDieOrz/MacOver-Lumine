// swift-tools-version: 6.2
// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation
import PackageDescription

func validatedMetallibDigest() -> String {
    let raw = Context.environment["MACOVER_METALLIB_SHA256"] ?? ""
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !trimmed.isEmpty else { return "" }
    let valid = trimmed.count == 64 && trimmed.unicodeScalars.allSatisfy {
        ("0" ... "9").contains($0) || ("a" ... "f").contains($0)
    }
    guard valid else {
        fatalError("MACOVER_METALLIB_SHA256 must be a 64-character lowercase hex string")
    }
    return trimmed
}

let metallibDigest = validatedMetallibDigest()
let digestCSettings: [CSetting] = metallibDigest.isEmpty
    ? []
    : [.define("MACOVER_METALLIB_SHA256", to: "\"\(metallibDigest)\"")]

let package = Package(
    name: "MacOverLumineServer",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "LumineSASHCore",
            targets: ["LumineSASHCore"]
        ),
        .executable(
            name: "macover-lumine-server",
            targets: ["macover-lumine-server"]
        ),
        .executable(
            name: "lumine-bench",
            targets: ["lumine-bench"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift", .upToNextMinor(from: "0.33.1")),
        .package(
            url: "https://github.com/ml-explore/mlx-swift-lm",
            .upToNextMinor(from: "3.33.0"),
            traits: []
        ),
    ],
    targets: [
        .target(
            name: "CMetallibDigest",
            path: "Sources/CMetallibDigest",
            cSettings: digestCSettings
        ),
        .target(
            name: "LumineSASHCore",
            dependencies: [
                "CMetallibDigest",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "MLXRandom", package: "mlx-swift"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXVLM", package: "mlx-swift-lm"),
            ],
            path: "Sources/LumineSASHCore",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "macover-lumine-server",
            dependencies: ["LumineSASHCore"],
            path: "Sources/macover-lumine-server",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "lumine-bench",
            dependencies: [
                "LumineSASHCore",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXVLM", package: "mlx-swift-lm"),
            ],
            path: "Sources/lumine-bench",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "LumineSASHCoreTests",
            dependencies: [
                "LumineSASHCore",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXVLM", package: "mlx-swift-lm"),
            ],
            path: "Tests/LumineSASHCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
    ]
)
