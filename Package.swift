// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SpaceGuard",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "SpaceGuardApp", targets: ["SpaceGuardApp"]),
        .library(name: "SpaceGuardCore", targets: ["SpaceGuardCore"]),
        .library(name: "SpaceGuardStorage", targets: ["SpaceGuardStorage"]),
        .library(name: "SpaceGuardScanner", targets: ["SpaceGuardScanner"]),
        .library(name: "SpaceGuardRadar", targets: ["SpaceGuardRadar"]),
        .library(name: "SpaceGuardRules", targets: ["SpaceGuardRules"]),
        .library(name: "SpaceGuardDeletion", targets: ["SpaceGuardDeletion"]),
        .library(name: "SpaceGuardUninstaller", targets: ["SpaceGuardUninstaller"]),
        .library(name: "SpaceGuardDedupe", targets: ["SpaceGuardDedupe"]),
        .library(name: "SpaceGuardAI", targets: ["SpaceGuardAI"]),
        .library(name: "SpaceGuardXPC", targets: ["SpaceGuardXPC"])
    ],
    targets: [
        .target(
            name: "SpaceGuardCore"
        ),
        .target(
            name: "SpaceGuardStorage",
            dependencies: ["SpaceGuardCore"]
        ),
        .target(
            name: "SpaceGuardScanner",
            dependencies: ["SpaceGuardCore", "SpaceGuardStorage"]
        ),
        .target(
            name: "SpaceGuardRadar",
            dependencies: ["SpaceGuardCore", "SpaceGuardStorage", "SpaceGuardScanner"]
        ),
        .target(
            name: "SpaceGuardRules",
            dependencies: ["SpaceGuardCore", "SpaceGuardStorage"]
        ),
        .target(
            name: "SpaceGuardDeletion",
            dependencies: ["SpaceGuardCore", "SpaceGuardStorage"]
        ),
        .target(
            name: "SpaceGuardUninstaller",
            dependencies: ["SpaceGuardCore", "SpaceGuardStorage", "SpaceGuardScanner"]
        ),
        .target(
            name: "SpaceGuardDedupe",
            dependencies: ["SpaceGuardCore", "SpaceGuardScanner"]
        ),
        .target(
            name: "SpaceGuardAI",
            dependencies: ["SpaceGuardCore", "SpaceGuardRules"]
        ),
        .target(
            name: "SpaceGuardXPC"
        ),
        .executableTarget(
            name: "SpaceGuardApp",
            dependencies: [
                "SpaceGuardCore",
                "SpaceGuardStorage",
                "SpaceGuardScanner",
                "SpaceGuardRadar",
                "SpaceGuardRules",
                "SpaceGuardDeletion",
                "SpaceGuardUninstaller",
                "SpaceGuardDedupe",
                "SpaceGuardAI"
            ],
            resources: [
                .process("Resources")
            ]
        ),
        .testTarget(
            name: "SpaceGuardCoreTests",
            dependencies: ["SpaceGuardCore"]
        ),
        .testTarget(
            name: "SpaceGuardAppTests",
            dependencies: [
                "SpaceGuardApp",
                "SpaceGuardCore"
            ]
        ),
        .testTarget(
            name: "SpaceGuardStorageTests",
            dependencies: ["SpaceGuardStorage", "SpaceGuardCore"]
        ),
        .testTarget(
            name: "SpaceGuardScannerTests",
            dependencies: ["SpaceGuardScanner", "SpaceGuardCore", "SpaceGuardStorage"]
        ),
        .testTarget(
            name: "SpaceGuardRulesTests",
            dependencies: ["SpaceGuardRules", "SpaceGuardCore"]
        ),
        .testTarget(
            name: "SpaceGuardDeletionTests",
            dependencies: ["SpaceGuardDeletion", "SpaceGuardCore"]
        ),
        .testTarget(
            name: "SpaceGuardRadarTests",
            dependencies: ["SpaceGuardRadar", "SpaceGuardCore"]
        ),
        .testTarget(
            name: "SpaceGuardUninstallerTests",
            dependencies: ["SpaceGuardUninstaller", "SpaceGuardCore", "SpaceGuardStorage"]
        ),
        .testTarget(
            name: "SpaceGuardDedupeTests",
            dependencies: ["SpaceGuardDedupe", "SpaceGuardCore", "SpaceGuardScanner"]
        ),
        .testTarget(
            name: "SpaceGuardAITests",
            dependencies: ["SpaceGuardAI", "SpaceGuardCore", "SpaceGuardRules"]
        ),
        .testTarget(
            name: "SpaceGuardXPCTests",
            dependencies: ["SpaceGuardXPC"]
        )
    ]
)
