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
        .library(name: "SpaceGuardScanner", targets: ["SpaceGuardScanner"]),
        .library(name: "SpaceGuardUninstaller", targets: ["SpaceGuardUninstaller"])
    ],
    targets: [
        .target(
            name: "SpaceGuardCore"
        ),
        .target(
            name: "SpaceGuardScanner",
            dependencies: ["SpaceGuardCore"]
        ),
        .target(
            name: "SpaceGuardUninstaller",
            dependencies: ["SpaceGuardCore", "SpaceGuardScanner"]
        ),
        .executableTarget(
            name: "SpaceGuardApp",
            dependencies: [
                "SpaceGuardCore",
                "SpaceGuardScanner",
                "SpaceGuardUninstaller"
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
            name: "SpaceGuardScannerTests",
            dependencies: ["SpaceGuardScanner", "SpaceGuardCore"]
        ),
        .testTarget(
            name: "SpaceGuardUninstallerTests",
            dependencies: ["SpaceGuardUninstaller", "SpaceGuardCore"]
        ),
        .testTarget(
            name: "SpaceGuardAppTests",
            dependencies: [
                "SpaceGuardApp",
                "SpaceGuardCore",
                "SpaceGuardScanner",
                "SpaceGuardUninstaller"
            ]
        )
    ]
)
