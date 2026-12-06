// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WisimiCore",
    platforms: [
        .iOS(.v18),
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "WisimiCore",
            type: .dynamic,
            targets: ["WisimiCore"]
        )
    ],
    targets: [
        .target(
            name: "WisimiCore",
            resources: [
                .copy("Resources/SileroVADWeights.bin")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault")
            ]
        ),
        .testTarget(
            name: "WisimiCoreTests",
            dependencies: ["WisimiCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault")
            ]
        )
    ]
)
