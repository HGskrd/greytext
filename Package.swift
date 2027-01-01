// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Greytext",
    platforms: [.macOS(.v13)],
    targets: [
        // Portable logic: hint index, model, rollout, typing tracker. No AppKit.
        .target(name: "GhostCore"),
        // The menu-bar app.
        .executableTarget(name: "Greytext", dependencies: ["GhostCore"], resources: [.copy("Fonts")]),
        .testTarget(name: "GhostCoreTests", dependencies: ["GhostCore"],
                    resources: [.copy("Fixtures")]),
        .testTarget(name: "GreytextTests", dependencies: ["Greytext"]),
    ]
)
