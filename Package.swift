// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TapticExcursion",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(
            name: "TapticExcursion",
            targets: ["TapticExcursion"]
        )
    ],
    targets: [
        .executableTarget(
            name: "TapticExcursion",
            path: "TapticExcursion",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("AppKit"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("IOKit"),
                .linkedFramework("SwiftUI")
            ]
        ),
        .testTarget(
            name: "TapticExcursionTests",
            dependencies: ["TapticExcursion"],
            path: "Tests/TapticExcursionTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
