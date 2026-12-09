// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MorphCore",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "MorphCore",
            targets: ["MorphCore"]
        )
    ],
    targets: [
        .target(
            name: "MorphCore",
            resources: [
                .process("Resources")
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .testTarget(
            name: "MorphCoreTests",
            dependencies: ["MorphCore"]
        )
    ]
)
