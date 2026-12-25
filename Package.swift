// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "BarKit",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "BarKit", targets: ["BarKitApp"]),
        .library(name: "CoreKit", targets: ["CoreKit"]),
        .library(name: "ModuleAPI", targets: ["ModuleAPI"]),
    ],
    targets: [
        .target(
            name: "CoreKit",
            path: "Sources/CoreKit"
        ),
        .target(
            name: "ModuleAPI",
            dependencies: ["CoreKit"],
            path: "Sources/ModuleAPI"
        ),
        .target(
            name: "NetSwitchModule",
            dependencies: ["CoreKit", "ModuleAPI"],
            path: "Sources/Modules/NetSwitchModule"
        ),
        .target(
            name: "FrpBarModule",
            dependencies: ["CoreKit", "ModuleAPI"],
            path: "Sources/Modules/FrpBarModule"
        ),
        .target(
            name: "ProxyBridgeModule",
            dependencies: ["CoreKit", "ModuleAPI"],
            path: "Sources/Modules/ProxyBridgeModule"
        ),
        .executableTarget(
            name: "BarKitApp",
            dependencies: ["CoreKit", "ModuleAPI", "NetSwitchModule", "FrpBarModule", "ProxyBridgeModule"],
            path: "Sources/BarKitApp"
        ),
        .testTarget(
            name: "BarKitTests",
            dependencies: ["CoreKit", "ModuleAPI", "NetSwitchModule", "FrpBarModule", "ProxyBridgeModule"],
            path: "Tests/BarKitTests"
        ),
    ]
)
