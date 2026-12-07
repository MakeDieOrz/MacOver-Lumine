// swift-tools-version: 6.0
// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import PackageDescription

let package = Package(
    name: "MacOverLumineMock",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "LumineMockCore",
            targets: ["LumineMockCore"]
        ),
        .executable(
            name: "macover-lumine-mock-server",
            targets: ["macover-lumine-mock-server"]
        ),
    ],
    dependencies: [],
    targets: [
        .target(
            name: "LumineMockCore",
            dependencies: []
        ),
        .executableTarget(
            name: "macover-lumine-mock-server",
            dependencies: ["LumineMockCore"]
        ),
        .testTarget(
            name: "LumineMockCoreTests",
            dependencies: ["LumineMockCore", "macover-lumine-mock-server"]
        ),
    ]
)
