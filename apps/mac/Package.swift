// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Foveo",
    platforms: [.macOS(.v14)],
    targets: [
        // Everything lives in FoveoKit so the tests can import it; the app is a one-line main.
        .target(name: "FoveoKit", path: "Sources/FoveoKit"),
        .executableTarget(name: "Foveo", dependencies: ["FoveoKit"], path: "Sources/Foveo"),
        .testTarget(name: "FoveoKitTests", dependencies: ["FoveoKit"], path: "Tests/FoveoKitTests"),
    ]
)
