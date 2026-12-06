// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "XeMenuBar",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "XeMenuBar",
            path: "Sources/XeMenuBar",
            linkerSettings: [
                .linkedFramework("Cocoa"),
                .linkedFramework("Metal"),
                .linkedFramework("IOKit"),
            ]
        )
    ]
)
