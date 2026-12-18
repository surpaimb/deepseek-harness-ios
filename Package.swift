// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "dsh-ios-runtime",
    platforms: [.iOS(.v15), .macOS(.v13), .watchOS(.v8)],
    products: [
        .library(name: "DSHRuntime", targets: ["DSHRuntime"]),
        .library(name: "DSHWatchSupport", targets: ["DSHWatchSupport"]),
        .library(name: "DSHMath", targets: ["DSHMath"]),
        .library(name: "DSHConnectorIcons", targets: ["DSHConnectorIcons"]),
    ],
    targets: [
        .target(name: "DSHWorkspacePOSIX"),
        .target(name: "DSHRuntime", dependencies: ["DSHWorkspacePOSIX"], resources: [
            .copy("Resources/BrowserEffects"), .copy("Resources/PageController"),
        ]),
        .target(name: "DSHWatchSupport"),
        .target(name: "DSHMath", resources: [.copy("Resources")]),
        .target(name: "DSHConnectorIcons", resources: [.process("Resources/BrandAssets.xcassets"), .copy("Resources/Notices")]),
        .testTarget(name: "DSHWatchSupportTests", dependencies: ["DSHWatchSupport"]),
        .testTarget(name: "DSHOAuthConnectorTests", dependencies: ["DSHRuntime"]),
        .testTarget(name: "DSHBotsTests", dependencies: ["DSHRuntime"]),
        .testTarget(name: "DSHRuntimeNativeTests", dependencies: ["DSHRuntime"]),
    ]
)
