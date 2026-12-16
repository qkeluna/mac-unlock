// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ProximityLock",
    platforms: [.macOS(.v13)],
    targets: [
        // Pure, platform-independent logic (RSSI smoothing, distance, lock/unlock policy).
        .target(name: "ProximityCore"),
        // The menu bar app itself (AppKit + CoreBluetooth).
        .executableTarget(name: "ProximityLock", dependencies: ["ProximityCore"]),
        .testTarget(name: "ProximityCoreTests", dependencies: ["ProximityCore"]),
    ]
)
