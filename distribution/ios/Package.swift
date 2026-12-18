// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "dsh-ios",
    platforms: [.iOS(.v15), .macOS(.v13)],
    products: [
        .library(name: "DSHLocalRuntime", targets: ["DSHLocalRuntime"]),
        .library(name: "DSHQuickJSPTC", targets: ["DSHQuickJSPTC"]),
    ],
    dependencies: [.package(path: "Runtime")],
    targets: [
        .binaryTarget(name: "NodeMobile", path: "NodeMobile.xcframework"),
        .target(
            name: "DSHLocalRuntime",
            dependencies: [
                .product(name: "DSHRuntime", package: "Runtime"),
                .target(name: "NodeMobile", condition: .when(platforms: [.iOS])),
            ],
            resources: [.copy("Engine")]
        ),
        .target(
            name: "DSHQuickJSPTC",
            dependencies: [
                .product(name: "DSHRuntime", package: "Runtime"),
                "DSHQuickJSNative",
            ],
            resources: [.copy("QuickJSLicenses")]
        ),
        .target(
            name: "DSHQuickJSNative",
            cSettings: [
                .headerSearchPath("QuickJS"),
                .define("_GNU_SOURCE"),
                .define("CONFIG_VERSION", to: "\"2026-06-04\""),
            ]
        ),
    ]
)
