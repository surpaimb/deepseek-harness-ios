import DSHRuntime
import Foundation

enum VerificationRuntimeProfile {
    private static let usesDigidemNode = Bundle.main.object(forInfoDictionaryKey: "DSHVerificationDigidemNode") as? Bool == true

    static let nodeVersion = usesDigidemNode ? "24.20.0" : "24.23.0"
    static let mobileVersion = "\(nodeVersion)-0"

    @MainActor
    static func makeRuntime(dataDirectory: URL) -> DSHEmbeddedRuntime {
        DSHEmbeddedRuntime(
            engineScript: Bundle.main.bundleURL.appendingPathComponent("Engine/main.mjs"),
            dataDirectory: dataDirectory,
            nodeProfile: usesDigidemNode ? .digidem24_20_0 : .projectDefault,
            nodeEntry: { argc, argv in node_start(argc, argv) }
        )
    }

    static func matches(_ info: DSHValue) -> Bool {
        info["protocolVersion"]?.integer == 1 && info["platform"]?.string == "ios" &&
            info["nodeVersion"]?.string == nodeVersion && info["mobileVersion"]?.string == mobileVersion
    }
}
