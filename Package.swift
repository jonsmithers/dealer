// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Dealer",
    platforms: [.macOS(.v14)],
    products: [
        // The daemon that keeps panes running while the app is closed (#107). bundle.sh puts it
        // at Contents/MacOS/dealer-daemon. Dealer's own executable product stays implicit.
        .executable(name: "dealer-daemon", targets: ["DealerDaemon"]),
    ],
    targets: [
        // Both from scripts/build-ghosttykit.sh, in one patched Ghostty tree (#112). They clash
        // (duplicate UBSan symbols, redefined C enums; #110), so no target may link both:
        // GhosttyKit is the app's, GhosttyVt the daemon's.
        .binaryTarget(name: "GhosttyKit", path: "vendor/GhosttyKit.xcframework"),
        .binaryTarget(name: "GhosttyVt", path: "vendor/GhosttyVt.xcframework"),
        // What the app and the daemon say to each other (#114). Foundation only.
        .target(
            name: "DealerDaemonProtocol",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Headless: Foundation and libghostty-vt, never AppKit, Metal or GhosttyKit.
        .executableTarget(
            name: "DealerDaemon",
            dependencies: ["GhosttyVt", "DealerDaemonProtocol"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "Dealer",
            dependencies: ["GhosttyKit", "DealerDaemonProtocol"],
            exclude: ["CLAUDE.md", "AGENTS.md"],  // agent notes, not a resource
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedFramework("AppKit"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreText"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOSurface"),
                .linkedFramework("Carbon"),
                .linkedFramework("UniformTypeIdentifiers"),
            ]
        ),
    ]
)
