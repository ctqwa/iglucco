// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "iGlucco",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "iGlucco",
            targets: ["iGlucco"]
        )
    ],
    targets: [
        .target(
            name: "iGlucco",
            path: "iGlucco",
            exclude: [
                "Info.plist",
                "iGlucco.entitlements",
                "Resources/Assets.xcassets",
                "iGluccoApp.swift"
            ],
            resources: [
                .copy("Resources")
            ],
            linkerSettings: [
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("CoreNFC", .when(platforms: [.iOS])),
                .linkedFramework("HealthKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("UserNotifications")
            ]
        ),
        .testTarget(
            name: "iGluccoTests",
            dependencies: ["iGlucco"],
            path: "Tests"
        )
    ]
)
