// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MorphCore",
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
