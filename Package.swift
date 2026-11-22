// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "dimmer",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "dimmer",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit"),
            ]
        ),
    ]
)
