// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "dsh-ios",
    platforms: [.iOS(.v15), .macOS(.v13)],
    products: [.library(name: "DSHLocalRuntime", targets: ["DSHLocalRuntime"])],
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
    ]
)
