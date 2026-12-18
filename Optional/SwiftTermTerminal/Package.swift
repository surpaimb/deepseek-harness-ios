// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DSHSwiftTermTerminal",
    platforms: [.iOS(.v15)],
    products: [.library(name: "DSHSwiftTermTerminal", targets: ["DSHSwiftTermTerminal"])],
    dependencies: [
        .package(name: "DSHRuntime", path: "../.."),
        .package(name: "SwiftTerm", path: "Vendor/SwiftTerm"),
    ],
    targets: [
        .target(name: "DSHSwiftTermTerminal", dependencies: [
            .product(name: "DSHRuntime", package: "DSHRuntime"),
            .product(name: "SwiftTerm", package: "SwiftTerm"),
        ]),
    ]
)
