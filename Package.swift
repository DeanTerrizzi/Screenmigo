// swift-tools-version:5.7
import PackageDescription

let package = Package(
    name: "Screenmigo",
    platforms: [.macOS(.v12)],
    products: [
        .executable(name: "Screenmigo", targets: ["Screenmigo"]),
    ],
    targets: [
        // Objective-C shims for private macOS APIs (virtual displays, in-memory TLS identities).
        .target(
            name: "ScreenmigoPrivate",
            path: "Sources/ScreenmigoPrivate",
            publicHeadersPath: "include",
            cSettings: [.unsafeFlags(["-fobjc-arc"])],
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Security"),
            ]
        ),
        // The macOS app: virtual display, capture, encoding, web server, UI.
        .executableTarget(
            name: "Screenmigo",
            dependencies: ["ScreenmigoPrivate"],
            path: "Sources/Screenmigo",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Network"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("IOSurface"),
                .linkedFramework("CoreImage"),
                .linkedFramework("ImageIO"),
                .linkedFramework("IOKit"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("ApplicationServices"),
            ]
        ),
    ]
)
