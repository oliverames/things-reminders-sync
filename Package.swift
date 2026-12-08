// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ThingsRemindersSync",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "ThingsRemindersSync", targets: ["ThingsRemindersSync"]),
        .library(name: "SyncCore", targets: ["SyncCore"]),
    ],
    targets: [
        .target(name: "SyncCore"),
        .executableTarget(name: "ThingsRemindersSync", dependencies: ["SyncCore"]),
        .executableTarget(name: "trs-admin", dependencies: ["SyncCore"]),
        .testTarget(name: "SyncCoreTests", dependencies: ["SyncCore"]),
    ]
)
