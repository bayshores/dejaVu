// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "dejaVu",
    platforms: [.macOS(.v14)],
    targets: [
        // The rolling buffer and the clip exporter. No UI, so it can be tested.
        .target(name: "DejaVuCore"),
        // The menu bar app.
        .executableTarget(name: "dejaVu", dependencies: ["DejaVuCore"]),
        .testTarget(name: "DejaVuCoreTests", dependencies: ["DejaVuCore"]),
    ]
)
