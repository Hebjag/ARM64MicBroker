// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MacMicBroker",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "SwiftMacMicBroker", targets: ["MacMicBroker"])
    ],
    targets: [
        .executableTarget(
            name: "MacMicBroker",
            path: "Sources",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CryptoKit")
            ]
        )
    ]
)
