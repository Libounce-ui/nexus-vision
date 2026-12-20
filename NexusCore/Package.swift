// swift-tools-version:5.9
// NexusCore — cœur pur Swift (Foundation uniquement) de Nexus Vision.
// Compile et se teste sur macOS, Linux et Windows avec `swift build` / `swift test`.
import PackageDescription

let package = Package(
    name: "NexusCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "NexusCore", targets: ["NexusCore"]),
    ],
    targets: [
        .target(
            name: "NexusCore",
            path: "Sources/NexusCore"
        ),
        .testTarget(
            name: "NexusCoreTests",
            dependencies: ["NexusCore"],
            path: "Tests/NexusCoreTests"
        ),
    ]
)
