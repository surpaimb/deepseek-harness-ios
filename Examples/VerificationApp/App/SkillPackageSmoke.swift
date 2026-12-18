#if DEBUG && targetEnvironment(simulator)
import DSHRuntime
import Foundation

enum SkillPackageSmoke {
    private struct InvalidResult: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { self.errorDescription = message }
    }

    static func run(using client: DSHClient) async throws {
        let id = "verification-notes"
        let document = DSHSkillDocument(markdown: """
            ---
            name: verification-notes
            description: Read a synthetic note on the simulator.
            disable-model-invocation: true
            metadata:
              version: 1
            ---
            Use the selected simulator note as context for the current reply.
            """, resources: [.init(path: "references/note.md", text: "A synthetic note")])
        let installed = try await client.installSkill(document).packages.first { $0.id == id }
        guard let installed, !installed.enabled, let summary = installed.skills.first,
              !summary.invocation.modelInvocable, summary.invocation.userInvocable,
              summary.metadata?["version"]?.integer == 1 else {
            throw InvalidResult("SKILL.md metadata or default invocation restrictions are missing")
        }
        try await client.changeSkillPackage(id, action: .enable)
        let session = try await client.createSession()
        try await client.prompt("/verification-notes Confirm the selected simulator note.", sessionID: session)
        let params = ["sessionId": DSHValue.string(session)]
        try await client.call("session/wait", params: params)
        let result = try await client.call("session/history", params: params)
        guard result["events"]?.array?.contains(where: {
            $0["type"]?.string == "user/message" && $0["data"]?["source"]?["kind"]?.string == "skill-invocation" &&
            $0["data"]?["source"]?["name"]?.string == id
        }) == true else { throw InvalidResult("DSH did not inject the user-selected skill") }
        let exported = try await client.exportSkillPackage(id)
        guard exported.skills == [document] else { throw InvalidResult("The exported skill differs from the installed package") }
        try await client.changeSkillPackage(id, action: .disable)
        guard try await !client.listSkills().contains(where: { $0.name == id }) else {
            throw InvalidResult("A disabled skill remained available to DSH")
        }
        try await client.changeSkillPackage(id, action: .remove)
    }
}
#endif
