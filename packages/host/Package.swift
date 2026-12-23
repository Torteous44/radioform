// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription
import Foundation

// Resolve the DSP static library relative to this manifest, independent of cwd.
let packageDir = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .standardizedFileURL
let dspBuildDir = packageDir
    .appendingPathComponent("../dsp/build")
    .standardizedFileURL
    .path

let package = Package(
    name: "RadioformHost",
    platforms: [
        .macOS(.v13)
    ],
    targets: [
        .target(
            name: "CRadioformAudio",
            path: "Sources/CRadioformAudio",
            publicHeadersPath: "include"
        ),
        .target(
            name: "CRadioformDSP",
            path: "Sources/CRadioformDSP",
            publicHeadersPath: "include"
        ),
        .target(
            name: "RadioformHostCore",
            dependencies: ["CRadioformAudio", "CRadioformDSP"],
            path: "Sources/RadioformHostCore",
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("IOKit"),
                .linkedFramework("Accelerate"),
                .linkedLibrary("c++"),
                .unsafeFlags([
                    "-L\(dspBuildDir)",
                    "-lradioform_dsp"
                ])
            ]
        ),
        .executableTarget(
            name: "RadioformHost",
            dependencies: ["RadioformHostCore"],
            path: "Sources/RadioformHost"
        ),
        .testTarget(
            name: "RadioformHostTests",
            dependencies: ["RadioformHostCore", "CRadioformAudio", "CRadioformDSP"],
            path: "Tests/RadioformHostTests"
        )
    ]
)
