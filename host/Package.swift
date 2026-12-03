// swift-tools-version:5.9
import PackageDescription
import Foundation

// magilink (Rust, built by link/build.sh) gives MagiHost a dial-by-ID remote endpoint.
let link = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../link").standardized.path

let package = Package(
    name: "MagiHost",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "MagiHost",
            path: "Sources/MagiHost",
            swiftSettings: [.unsafeFlags(["-swift-version", "5", "-I", link + "/include"])],
            linkerSettings: [
                .unsafeFlags(["-L", link + "/out/macos"]),
                .linkedLibrary("resolv"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("Security"),
                .linkedFramework("CoreFoundation"),
            ]
        )
    ]
)
