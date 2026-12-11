// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "QuickLookVideo",
    platforms: [
        .macOS(.v12)
    ],
    dependencies: [
        .package(url: "https://github.com/mpvkit/MPVKit.git", exact: "1.1.0-n9.0.2")
    ],
    targets: [
        .executableTarget(
            name: "QuickLookVideo",
            path: "Sources/App"
        ),
        .executableTarget(
            name: "VideoQL",
            dependencies: [
                .product(name: "MPVKit", package: "MPVKit")
            ],
            path: "Sources/Extension",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("QuickLookUI"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        )
    ]
)
