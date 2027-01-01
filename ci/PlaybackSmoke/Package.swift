// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PlaybackSmoke",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/mpvkit/MPVKit.git", exact: "1.1.1")
    ],
    targets: [
        .executableTarget(
            name: "PlaybackSmoke",
            dependencies: [.product(name: "MPVKit", package: "MPVKit")],
            path: "Sources",
            linkerSettings: [
                .linkedFramework("Cocoa"), .linkedFramework("OpenGL"),
                .linkedFramework("IOKit"), .linkedFramework("AudioUnit"),
                .linkedFramework("CoreText"), .linkedFramework("QuartzCore"),
                .linkedFramework("CoreGraphics"), .linkedFramework("CoreImage"),
                .linkedFramework("CoreServices"), .linkedFramework("Security")
            ]
        )
    ]
)
