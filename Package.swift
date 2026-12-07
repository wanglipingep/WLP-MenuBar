// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "WLPMenuBar",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "WLPMenuBar", targets: ["WLPMenuBar"])
    ],
    targets: [
        .executableTarget(
            name: "WLPMenuBar",
            path: "Sources/WLPMenuBar",
            linkerSettings: [
                .linkedFramework("Cocoa"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("Carbon")
            ]
        )
    ]
)
