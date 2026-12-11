// swift-tools-version: 5.7
import PackageDescription

let package = Package(
    name: "iDebugCommandKit",
    platforms: [
        .iOS(.v13)
    ],
    products: [
        .library(
            name: "iDebugCommandKit",
            targets: ["iDebugCommandKit"]
        ),
        .library(
            name: "iDebugCommandKitObjC",
            targets: ["iDebugCommandKitObjC"]
        )
    ],
    targets: [
        .target(
            name: "iDebugCommandKit",
            swiftSettings: [
                .define("I_DEBUG_COMMAND_KIT", .when(configuration: .debug))
            ]
        ),
        .target(
            name: "iDebugCommandKitObjC",
            publicHeadersPath: "include",
            cSettings: [
                .define("I_DEBUG_COMMAND_KIT", to: "1", .when(configuration: .debug))
            ]
        )
    ]
)
