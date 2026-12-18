// swift-tools-version: 5.9
import PackageDescription

// The staged package contains the unmodified SwiftTerm rendering library.
let package = Package(
    name: "SwiftTerm",
    platforms: [.iOS(.v15)],
    products: [.library(name: "SwiftTerm", targets: ["SwiftTerm"])],
    targets: [
        .target(
            name: "SwiftTerm",
            path: ".",
            exclude: ["Sources/SwiftTerm/Mac/README.md", "SourceRevision.txt"],
            sources: ["Sources/SwiftTerm"],
            resources: [.copy("LICENSE")]
        ),
    ]
)
