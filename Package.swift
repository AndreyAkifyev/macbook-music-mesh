// swift-tools-version: 6.0

import Foundation
import PackageDescription

let cltFrameworksPath = "/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
let cltUsrLibPath = "/Library/Developer/CommandLineTools/Library/Developer/usr/lib"
let hasCLTTestingFramework = FileManager.default.fileExists(
    atPath: "\(cltFrameworksPath)/Testing.framework"
)

let testSwiftSettings: [SwiftSetting] = hasCLTTestingFramework
    ? [.unsafeFlags(["-F", cltFrameworksPath])]
    : []

let testLinkerSettings: [LinkerSetting] = hasCLTTestingFramework
    ? [
        .unsafeFlags([
            "-F", cltFrameworksPath,
            "-Xlinker", "-rpath", "-Xlinker", cltFrameworksPath,
            "-Xlinker", "-rpath", "-Xlinker", cltUsrLibPath
        ])
    ]
    : []

let package = Package(
    name: "MeshAudio",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "MeshCore", targets: ["MeshCore"]),
        .library(name: "MeshNet", targets: ["MeshNet"]),
        .library(name: "MeshAudioIO", targets: ["MeshAudioIO"]),
        .executable(name: "MeshAudioApp", targets: ["MeshAudioApp"])
    ],
    targets: [
        .target(
            name: "MeshCore",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("Accelerate")
            ]
        ),
        .target(
            name: "MeshNet",
            dependencies: ["MeshCore"]
        ),
        .target(
            name: "MeshAudioIO",
            dependencies: ["MeshCore"],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("IOKit"),
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "MeshAudioApp",
            dependencies: ["MeshCore", "MeshNet", "MeshAudioIO"],
            linkerSettings: [
                // Apple's macOS SDK annotates CATapDescription as macOS 12.0 even though
                // the class symbol was introduced in macOS 14.2 alongside CoreAudio Process
                // Taps. Weak-linking CoreAudio ensures _OBJC_CLASS_$_CATapDescription is
                // weak-imported so MeshAudio.app launches cleanly on macOS 13.0–14.1 Airs.
                .unsafeFlags(["-Xlinker", "-weak_framework", "-Xlinker", "CoreAudio"])
            ]
        ),
        .testTarget(
            name: "MeshCoreTests",
            dependencies: ["MeshCore"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "MeshNetTests",
            dependencies: ["MeshNet", "MeshCore", "MeshAudioIO"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "MeshAudioIOTests",
            dependencies: ["MeshAudioIO", "MeshCore"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "MeshAudioAppTests",
            dependencies: ["MeshAudioApp", "MeshAudioIO", "MeshCore", "MeshNet"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        )
    ],
    swiftLanguageModes: [.v5]
)
