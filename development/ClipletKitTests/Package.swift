// swift-tools-version:5.10
// The tests of ClipletKit, in a package of their own so the app's package holds only
// what the app is built from. Run `swift test` in this folder.
import PackageDescription

let package = Package(
    name: "ClipletKitTests",
    platforms: [.iOS(.v17), .macOS(.v14)],
    dependencies: [
        .package(path: "../../ClipletKit"),
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        .testTarget(name: "ClipletKitTests", dependencies: [
            .product(name: "ClipletKit", package: "ClipletKit"),
            .product(name: "GRDB", package: "GRDB.swift"),
        ]),
        .testTarget(name: "ClipletUITests", dependencies: [
            .product(name: "ClipletKit", package: "ClipletKit"),
            .product(name: "ClipletCloud", package: "ClipletKit"),
            .product(name: "ClipletUI", package: "ClipletKit"),
            .product(name: "GRDB", package: "GRDB.swift"),
        ]),
        .testTarget(name: "ClipletCloudTests", dependencies: [
            .product(name: "ClipletKit", package: "ClipletKit"),
            .product(name: "ClipletCloud", package: "ClipletKit"),
            .product(name: "GRDB", package: "GRDB.swift"),
        ]),
    ]
)
