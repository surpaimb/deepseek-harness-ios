// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DSHNativeMath",
    platforms: [.iOS(.v15)],
    products: [.library(name: "DSHNativeMath", targets: ["DSHNativeMath"])],
    dependencies: [
        .package(name: "dsh-ios-runtime", path: "../.."),
        .package(url: "https://github.com/mgriebling/SwiftMath.git", exact: "1.7.3"),
    ],
    targets: [
        .target(
            name: "DSHNativeMath",
            dependencies: [
                .product(name: "DSHMath", package: "dsh-ios-runtime"),
                .product(name: "SwiftMath", package: "SwiftMath"),
            ],
            resources: [.copy("Licenses")]
        ),
    ]
)
