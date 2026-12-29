// swift-tools-version:5.10
// Shared code for the Cliplet iOS app, its "Copy to clipboard history" action extension and the Mac app:
// the local SQLite store (same schema as clipletLinux), classification, capture, search and
// boards. ClipletCloud adds the Supabase sync, and ClipletUI holds the models and views the iOS and
// Mac apps have in common; only the apps link these two, so the extension stays small.
// The tests are in development/ClipletKitTests.
import PackageDescription

let package = Package(
    name: "ClipletKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "ClipletKit", targets: ["ClipletKit"]),
        .library(name: "ClipletCloud", targets: ["ClipletCloud"]),
        .library(name: "ClipletUI", targets: ["ClipletUI"]),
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
        .target(
            name: "ClipletCloud",
            dependencies: [
                "ClipletKit",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .target(name: "ClipletUI", dependencies: ["ClipletKit", "ClipletCloud"]),
    ]
)
