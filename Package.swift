// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ApiStudio",
    platforms: [
        .iOS(.v13),
        // macOS is here so `swift test` runs on a Mac; the SDK targets iOS.
        .macOS(.v10_15),
    ],
    products: [
        .library(name: "ApiStudio", targets: ["ApiStudio"]),
    ],
    targets: [
        .target(name: "ApiStudio", path: "Sources/ApiStudio"),
        // Test helper: a process that starts the SDK and crashes, for the end-to-end crash tests.
        .executableTarget(name: "CrashProbe", dependencies: ["ApiStudio"], path: "Sources/CrashProbe"),
        .testTarget(name: "ApiStudioTests", dependencies: ["ApiStudio", "CrashProbe"], path: "Tests/ApiStudioTests"),
    ]
)
