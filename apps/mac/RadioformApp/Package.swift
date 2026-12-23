// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "RadioformApp",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(
            name: "RadioformApp",
            targets: ["RadioformApp"]
        )
    ],
    dependencies: [
        // Sparkle 2.x for auto-updates
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.5.0")
    ],
    targets: [
        .target(
            name: "RadioformAppCore",
            path: "Sources/Core"
        ),
        .executableTarget(
            name: "RadioformApp",
            dependencies: [
                "RadioformAppCore",
                .product(name: "Sparkle", package: "Sparkle")
            ],
            path: "Sources",
            exclude: ["Core"],
            resources: [
                .copy("Resources")
            ]
        ),
        .testTarget(
            name: "RadioformAppCoreTests",
            dependencies: ["RadioformAppCore"],
            path: "Tests/RadioformAppCoreTests"
        )
    ]
)
