import Foundation

/// The demo uses one normal account and workspace. Simulator fixtures have their own copies.
struct VerificationHarnessScope {
    let accountID: String
    let workspaceID: String
    let preferences: UserDefaults
    let fixtureEndpoint: URL?

    init() {
        #if DEBUG && targetEnvironment(simulator) && DSH_MINI_APP_WIDGET
        let marker = URL.applicationSupportDirectory.appendingPathComponent("DSHControlProgressFixture.json")
        if let fixture = try? Self.readFixture(at: marker),
           let preferences = UserDefaults(suiteName: "dev.dshruntime.verification.progress-\(fixture.id.uuidString.lowercased())") {
            let scope = "verification-progress-" + fixture.id.uuidString.lowercased()
            accountID = scope
            workspaceID = scope
            self.preferences = preferences
            fixtureEndpoint = URL(string: "http://127.0.0.1:\(fixture.port)")
            return
        }
        #endif
        accountID = "verification"
        workspaceID = "verification"
        preferences = .standard
        fixtureEndpoint = nil
    }

    var supportRoot: URL {
        let root = URL.applicationSupportDirectory.appendingPathComponent("DSH", isDirectory: true)
        if fixtureEndpoint == nil { return root }
        return root.appendingPathComponent("ProgressFixtures", isDirectory: true)
            .appendingPathComponent(accountID, isDirectory: true)
    }

    #if DEBUG && targetEnvironment(simulator) && DSH_MINI_APP_WIDGET
    private struct Fixture: Decodable {
        let id: UUID
        let port: Int
    }

    private static func readFixture(at marker: URL) throws -> Fixture? {
        let handle = try FileHandle(forReadingFrom: marker)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: 513), data.count <= 512 else { return nil }
        let decoded = try JSONDecoder().decode(Fixture.self, from: data)
        return (1024...65535).contains(decoded.port) ? decoded : nil
    }
    #endif
}
