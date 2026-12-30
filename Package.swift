// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MenuBarApp",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/anomalyco/tear", exact: "0.4.0"),
    ],
    targets: [
        .target(
            name: "HIDPP",
            path: "Sources/HIDPP",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreBluetooth"),
            ]
        ),
        .target(name: "AppCore"),
        .target(
            name: "DeviceCore",
            dependencies: ["HIDPP", "AppCore"],
            path: "Sources/DeviceCore"
        ),
        .target(
            name: "AppRuntime",
            dependencies: ["AppCore", "DeviceCore"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .target(
            name: "MenuBarUI",
            dependencies: ["AppCore"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .executableTarget(
            name: "MXControl",
            dependencies: ["AppCore", "AppRuntime", "MenuBarUI"],
            path: "Sources/MXControl",
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .executableTarget(
            name: "Snapshot",
            dependencies: ["AppCore", "MenuBarUI"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .executableTarget(
            name: "ModelHost",
            dependencies: [
                "AppCore",
                "AppRuntime",
                "DeviceCore",
                .product(name: "TearHost", package: "tear"),
            ],
            path: "Tests/ModelHost"
        ),
        .testTarget(
            name: "AppCoreTests",
            dependencies: [
                "AppCore",
                .product(name: "TearPBT", package: "tear"),
                .product(name: "TearPBTSwiftTesting", package: "tear"),
            ]
        ),
        .testTarget(
            name: "HIDPPTests",
            dependencies: [
                "HIDPP",
                .product(name: "TearPBT", package: "tear"),
                .product(name: "TearPBTXCTest", package: "tear"),
            ],
            path: "Tests/HIDPPTests",
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "AppRuntimeTests",
            dependencies: ["AppRuntime", "AppCore"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "DeviceCoreTests",
            dependencies: [
                "DeviceCore",
                "HIDPP",
                "AppCore",
                .product(name: "TearPBT", package: "tear"),
                .product(name: "TearPBTSwiftTesting", package: "tear"),
            ],
            path: "Tests/DeviceCoreTests"
        ),
    ]
)
