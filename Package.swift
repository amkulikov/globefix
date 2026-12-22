// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "globefix",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .executable(name: "globefix", targets: ["globefix"]),
    ],
    targets: [
        .executableTarget(
            name: "globefix",
            path: "Sources/globefix",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreGraphics"),
            ]
        ),
        .testTarget(
            name: "globefixTests",
            dependencies: ["globefix"],
            path: "Tests/globefixTests"
        ),
    ]
)
