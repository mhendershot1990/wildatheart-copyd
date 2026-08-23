// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Offload",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        .target(name: "Cxxhash"),
        .target(name: "LibraryKit",
                dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "CopyEngineKit", dependencies: ["LibraryKit", "Cxxhash"]),
        .target(name: "ThumbnailKit", dependencies: ["LibraryKit"]),
        .executableTarget(name: "Offload",
                dependencies: ["LibraryKit", "CopyEngineKit", "ThumbnailKit"]),
        .testTarget(name: "LibraryKitTests", dependencies: ["LibraryKit"]),
        .testTarget(name: "CopyEngineKitTests", dependencies: ["CopyEngineKit", "LibraryKit"]),
        .testTarget(
            name: "ThumbnailKitTests",
            dependencies: ["ThumbnailKit", "LibraryKit", .product(name: "GRDB", package: "GRDB.swift")]
        ),
    ],
    swiftLanguageModes: [.v5]   // keep Sendable strictness as warnings, not errors — do not fight Swift 6 strict concurrency in v1
)
