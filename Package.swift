// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "alight",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "AlightCore"),
        .executableTarget(name: "alight", dependencies: ["AlightCore"]),
        .testTarget(name: "AlightCoreTests", dependencies: ["AlightCore"]),
    ]
)
