// swift-tools-version:5.10
// Shared code for the Cliplet iOS app and its "Copy to clipboard history" action extension:
// the local SQLite store (same schema as clipletLinux), classification, capture, search and
// boards. ClipletCloud adds the Supabase sync; only the app links it, so the extension stays small.
// The tests are in development/ClipletKitTests.
import PackageDescription

let package = Package(
    name: "ClipletKit",
    platforms: [.iOS(.v17), .macOS(.v14)], // macOS only so the tests run on the Mac
    products: [
        .library(name: "ClipletKit", targets: ["ClipletKit"]),
        .library(name: "ClipletCloud", targets: ["ClipletCloud"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        // libsodium: XChaCha20-Poly1305 and Argon2id, which CryptoKit doesn't have.
        .package(url: "https://github.com/jedisct1/swift-sodium.git", from: "0.12.0"),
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
                .product(name: "Clibsodium", package: "swift-sodium"),
            ]
        ),
    ]
)
