// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "vjbake",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "vjbake",
            path: "Sources/vjbake")
    ]
)
