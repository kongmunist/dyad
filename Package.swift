// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Dyad",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "Dyad", targets: ["Dyad"]),
        .library(name: "DyadZstd", type: .dynamic, targets: ["DyadZstd"]),
    ],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "DyadZstd", exclude: ["LICENSE", "README.md"]),
        .target(name: "DyadCore", dependencies: ["CSQLite"]),
        .target(
            name: "AudioDeviceBridge",
            cSettings: [.unsafeFlags(["-fobjc-arc"])],
            linkerSettings: [
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("IOKit"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreMediaIO"),
            ]
        ),
        .executableTarget(
            name: "Dyad",
            dependencies: ["DyadCore", "AudioDeviceBridge"],
            linkerSettings: [
                .linkedFramework("Carbon"),
                .linkedFramework("IOKit"),
                .linkedFramework("IOBluetooth"),
                .linkedFramework("CoreMediaIO"),
                .linkedFramework("AudioToolbox"),
            ]
        ),
        .testTarget(
            name: "DyadCoreTests",
            dependencies: ["DyadCore", "CSQLite", "AudioDeviceBridge"]
        ),
    ]
)
