// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MacUnlock",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "MacUnlock", targets: ["MacUnlock"])
    ],
    targets: [
        .target(name: "MacUnlockCore"),
        .executableTarget(
            name: "MacUnlock",
            dependencies: ["MacUnlockCore"],
            path: "Sources/MacUnlock"
        ),
        .testTarget(name: "MacUnlockCoreTests", dependencies: ["MacUnlockCore"])
    ]
)
