// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CompanionSmoke",
    platforms: [.macOS(.v13)],
    dependencies: [.package(name: "dsh-ios-runtime", path: "../..")],
    targets: [.executableTarget(name: "CompanionSmoke", dependencies: [
        .product(name: "DSHRuntime", package: "dsh-ios-runtime"),
    ], path: "Sources")]
)
