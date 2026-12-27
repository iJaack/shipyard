// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Shipyard",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .library(name: "ShipyardCore", targets: ["ShipyardCore"]),
        .executable(name: "Shipyard", targets: ["Shipyard"]),
        .executable(name: "shipyard-cli", targets: ["ShipyardCLI"]),
    ],
    targets: [
        .target(
            name: "ShipyardCore",
            path: "Sources/ShipyardCore"
        ),
        .executableTarget(
            name: "Shipyard",
            dependencies: ["ShipyardCore"],
            path: "Sources/Shipyard",
            // SwiftPM marks the app as built for the oldest macOS it runs on, and macOS then draws the old controls.
            // This names a newer SDK, so every build gets Liquid Glass.
            linkerSettings: [.unsafeFlags(
                ["-Xlinker", "-platform_version", "-Xlinker", "macos", "-Xlinker", "15.0", "-Xlinker", "27.0"],
                .when(platforms: [.macOS])
            )]
        ),
        .executableTarget(
            name: "ShipyardCLI",
            dependencies: [
                "ShipyardCore",
            ],
            path: "Sources/ShipyardCLI"
        ),
        .testTarget(
            name: "ShipyardCoreTests",
            dependencies: [
                "ShipyardCore",
            ],
            path: "Tests/ShipyardCoreTests"
        ),
    ]
)
