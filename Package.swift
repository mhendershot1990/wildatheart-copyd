// swift-tools-version: 6.0
import PackageDescription

// wah-copyd: the copy engine behind Wild at Heart offloads. The SwiftUI
// "Offload" app that used to live here was retired in favour of the
// Electron launcher; its last version is tagged `v2-gui-final` and its
// sources are kept (unbuilt) under `Archive/OffloadGUI`.
let package = Package(
    name: "wah-copy",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "wah-copyd", targets: ["WahCopyd"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        .target(name: "Cxxhash"),
        .target(name: "LibraryKit",
                dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "CopyEngineKit", dependencies: ["LibraryKit", "Cxxhash"]),
        .target(name: "ThumbnailKit", dependencies: ["LibraryKit"]),
        .target(name: "CopydCore",
                dependencies: ["CopyEngineKit", "LibraryKit", .product(name: "GRDB", package: "GRDB.swift")]),
        .executableTarget(name: "WahCopyd", dependencies: ["CopydCore"]),
        .testTarget(name: "LibraryKitTests", dependencies: ["LibraryKit"]),
        .testTarget(name: "CopyEngineKitTests", dependencies: ["CopyEngineKit", "LibraryKit"]),
        .testTarget(
            name: "ThumbnailKitTests",
            dependencies: ["ThumbnailKit", "LibraryKit", .product(name: "GRDB", package: "GRDB.swift")]
        ),
        .testTarget(
            name: "CopydCoreTests",
            dependencies: ["CopydCore", "CopyEngineKit", "LibraryKit", "WahCopyd",
                           .product(name: "GRDB", package: "GRDB.swift")],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v5]   // keep Sendable strictness as warnings, not errors — do not fight Swift 6 strict concurrency in v1
)
