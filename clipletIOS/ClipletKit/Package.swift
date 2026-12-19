// swift-tools-version:5.10
// Shared code for the Cliplet iOS app and its "Copy to clipboard history" action extension:
// the local SQLite store (same schema as clipletLinux), classification and capture.
import PackageDescription

let package = Package(
    name: "ClipletKit",
    platforms: [.iOS(.v17), .macOS(.v14)], // macOS only so `swift test` runs on the Mac
    products: [
        .library(name: "ClipletKit", targets: ["ClipletKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        .target(
            name: "ClipletKit",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")],
            resources: [.copy("Resources/schema.sql")]
        ),
        .testTarget(name: "ClipletKitTests", dependencies: ["ClipletKit"]),
    ]
)
