// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MagiHost",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "MagiHost",
            path: "Sources/MagiHost",
            swiftSettings: [.unsafeFlags(["-swift-version", "5"])]
        )
    ]
)
