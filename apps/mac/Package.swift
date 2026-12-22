// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Foveo",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
    ],
    targets: [
        .target(name: "FoveoTransport"),
        .target(name: "FoveoAtomics"),
        .target(
            name: "FoveoKit",
            dependencies: [
                "FoveoTransport",
                "FoveoAtomics",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/FoveoKit"
        ),
        .executableTarget(name: "Foveo", dependencies: ["FoveoKit"], path: "Sources/Foveo"),
        .executableTarget(name: "foveo-mcp", dependencies: ["FoveoTransport"], path: "Sources/FoveoMCP"),
        // Test host only: runs the Hands Accessibility scenarios in a running app process.
        .executableTarget(name: "foveo-hands-lab", dependencies: ["FoveoKit"], path: "Sources/HandsLabHost"),
        // Test/eval helper only: zero-CLT CGEvent Escape takeover trigger for disposable macOS VMs. Never shipped in Foveo.app.
        .executableTarget(name: "foveo-eval-helper", path: "Sources/HandsEvalHelper"),
        .testTarget(name: "FoveoKitTests", dependencies: ["FoveoKit"], path: "Tests/FoveoKitTests"),
    ]
)
