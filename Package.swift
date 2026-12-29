// swift-tools-version: 6.0
// SPDX-License-Identifier: MIT

import PackageDescription

let package = Package(
    name: "CodingRewind",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "coding-rewind", targets: ["CodingRewindCLI"]),
        .executable(name: "coding-rewind-sidecar", targets: ["ConversationSidecar"]),
        .library(
            name: "CodingRewindCore",
            targets: ["CodingRewindCore"]
        ),
        .executable(
            name: "CodingRewindApp",
            targets: ["CodingRewindApp"]
        )
    ],
    dependencies: [.package(path: "Vendor/KeyboardShortcuts")],
    targets: [
        .executableTarget(
            name: "CodingRewindCLI",
            dependencies: ["CodingRewindCore"],
            exclude: ["README.md"]
        ),
        .executableTarget(
            name: "ConversationSidecar",
            dependencies: ["CodingRewindCore"],
            exclude: ["README.md"]
        ),
        .target(
            name: "CodingRewindCore",
            exclude: ["README.md"]
        ),
        .executableTarget(
            name: "CodingRewindApp",
            dependencies: ["CodingRewindCore", .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts")],
            exclude: ["README.md", "Library/README.md"]
        ),
        .executableTarget(
            name: "ShortcutConflictFixture",
            path: "Tests/Support/ShortcutConflictFixture"
        ),
        .target(name: "TestSynchronization", path: "Tests/Support/TestSynchronization"),
        .testTarget(
            name: "CodingRewindAppTests",
            dependencies: ["TestSynchronization", "CodingRewindApp", "ShortcutConflictFixture", .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts")]
        ),
        .testTarget(
            name: "CodingRewindCoreTests",
            dependencies: ["TestSynchronization", "CodingRewindCore"]
        ),
        .testTarget(
            name: "CodingRewindCLITests",
            dependencies: [
                "TestSynchronization",
                "CodingRewindCLI",
                "CodingRewindCore",
                "ConversationSidecar"
            ]
        )
    ]
)
