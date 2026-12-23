// swift-tools-version: 6.0
import PackageDescription

// Rules of the app that do not depend on the screen. Foundation only, so the tests run without a Mac.
let package = Package(
    name: "Core",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "Core", targets: ["Core"])],
    targets: [
        .target(name: "Core"),
        .testTarget(name: "CoreTests", dependencies: ["Core"]),
    ]
)
