// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Foveo",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "FoveoTransport"),
        .target(name: "FoveoKit", dependencies: ["FoveoTransport"], path: "Sources/FoveoKit"),
        .executableTarget(name: "Foveo", dependencies: ["FoveoKit"], path: "Sources/Foveo"),
        .executableTarget(name: "foveo-mcp", dependencies: ["FoveoTransport"], path: "Sources/FoveoMCP"),
        .testTarget(name: "FoveoKitTests", dependencies: ["FoveoKit"], path: "Tests/FoveoKitTests"),
    ]
)
