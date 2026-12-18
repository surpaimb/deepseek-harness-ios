import DSHRuntime
import Foundation
import SwiftUI
import UniformTypeIdentifiers

@main
struct ShareInboxApp: App {
    var body: some Scene {
        WindowGroup { InboxView() }
    }
}

@MainActor
private struct InboxView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var entries: [DSHShareInboxEntry.Summary] = []
    @State private var status = ""
    @State private var destination = "inbox-project"
    @State private var draft: PromptDraft?

    private struct PromptDraft: Identifiable {
        let id = UUID()
        var text: String
    }

    var body: some View {
        NavigationStack {
            List {
                Picker("Workspace", selection: $destination) {
                    Text("Project Inbox").tag("inbox-project")
                    Text("Research").tag("inbox-research")
                }
                ForEach(entries) { entry in
                    ForEach(entry.attachments) { attachment in
                        HStack {
                            Text(attachment.name)
                            Spacer()
                            if attachment.kind == .text || attachment.kind == .link {
                                Button {
                                    Task { await prepareDraft(attachment.id, from: entry.id) }
                                } label: {
                                    Image(systemName: "square.and.pencil")
                                        .frame(minWidth: 44, minHeight: 44)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Draft from \(attachment.name)")
                            }
                            Button {
                                Task { await copy(attachment, from: entry.id) }
                            } label: {
                                Image(systemName: "tray.and.arrow.down")
                                    .frame(minWidth: 44, minHeight: 44)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Copy \(attachment.name) to workspace")
                        }
                    }
                }
                if !status.isEmpty { Text(status) }
            }
            .navigationTitle("Share Inbox")
            .toolbar {
                #if DEBUG && targetEnvironment(simulator)
                if let link = ProcessInfo.processInfo.environment["DSH_SHARE_FIXTURE_URL"].flatMap(URL.init(string:)) {
                    ShareLink(item: link, preview: SharePreview("Test link")) { Image(systemName: "square.and.arrow.up") }
                        .accessibilityLabel("Share test link")
                }
                #endif
                Button { Task { await refresh() } } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Refresh inbox")
            }
            .sheet(item: $draft) { item in
                PromptDraftView(text: item.text)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await refresh() } }
            }
            .task {
                let args = ProcessInfo.processInfo.arguments
                if args.count == 3, args[1] == "--share-smoke", let id = UUID(uuidString: args[2]) {
                    await runSmoke(id)
                } else {
                    await refresh()
                }
            }
        }
    }

    private func refresh() async {
        do { entries = try await DSHShareInbox(appGroup: ShareSampleConfiguration.appGroup).list() }
        catch { status = error.localizedDescription }
    }

    private func prepareDraft(_ attachment: UUID, from entry: UUID) async {
        do {
            let inbox = try DSHShareInbox(appGroup: ShareSampleConfiguration.appGroup)
            draft = PromptDraft(text: try await inbox.promptDraft(from: entry, selecting: [attachment]))
        } catch {
            status = error.localizedDescription
        }
    }

    private func copy(_ attachment: DSHShareAttachment.Summary, from entry: UUID) async {
        do {
            let workspace = try DSHWorkspace(id: destination)
            let inbox = try DSHShareInbox(appGroup: ShareSampleConfiguration.appGroup)
            try await inbox.copyAttachment(attachment.id, from: entry, to: workspace, path: attachment.name)
            status = "Copied to workspace"
        } catch {
            status = error.localizedDescription
        }
    }

    private struct Report: Encodable {
        let passed: Bool
        let checks: [String: Bool]
        var error: String? = nil
    }

    private func runSmoke(_ id: UUID) async {
        let report: Report
        do {
            let checks = try await exercise(id)
            report = Report(passed: checks.values.allSatisfy { $0 }, checks: checks)
        } catch {
            report = Report(passed: false, checks: [:], error: error.localizedDescription)
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: URL.documentsDirectory.appendingPathComponent("\(id.uuidString).json"), options: .atomic)
        } catch {
            status = error.localizedDescription
        }
    }

    private func exercise(_ id: UUID) async throws -> [String: Bool] {
        let group = ShareSampleConfiguration.appGroup
        guard DSHShareInbox.availability(appGroup: group) == .available else { throw DSHShareInboxError.appGroupUnavailable }
        let writer = try DSHShareInbox(appGroup: group)
        let reader = try DSHShareInbox(appGroup: group)
        let fixture = Data("Synthetic shared file".utf8)
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(id.uuidString).bin")
        try fixture.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let file = NSItemProvider()
        file.suggestedName = "fixture.bin"
        file.registerFileRepresentation(forTypeIdentifier: UTType.data.identifier, fileOptions: [], visibility: .ownProcess) { completion in
            completion(fileURL, false, nil)
            return nil
        }
        guard let fixtureLink = URL(string: "https://example.invalid/shared") else { throw DSHShareInboxError.invalidAttachment }
        let fileReference = NSItemProvider(object: fileURL as NSURL)
        fileReference.suggestedName = "file-reference.bin"
        let attachments = try await DSHShareCapture.capture(from: [
            NSItemProvider(object: "Synthetic text" as NSString),
            NSItemProvider(object: fixtureLink as NSURL),
            file,
            fileReference,
        ])
        let notice = try await writer.append(attachments)
        let listed = try await reader.list().contains(notice)
        let entry = try await reader.open(notice.id)
        let promptAttachments = entry.attachments.filter { $0.summary.kind == .text || $0.summary.kind == .link }
        let draftText = try await reader.promptDraft(from: entry.id, selecting: promptAttachments.reversed().map(\.id))
        let workspace = try DSHWorkspace(id: "share-fixture-\(id.uuidString)")
        for attachment in entry.attachments {
            try await reader.copyAttachment(attachment.id, from: entry.id, to: workspace, path: attachment.summary.name)
        }
        let text = try await workspace.read("Shared Text.txt")
        let link = try await workspace.read("Shared Link.txt")
        let fileData = try await workspace.read("fixture.bin")
        let referenceData = try await workspace.read("file-reference.bin")
        guard let fileAttachment = entry.attachments.first(where: { $0.summary.name == "fixture.bin" }) else {
            throw DSHShareInboxError.entryNotFound
        }
        let fileDraftRejected: Bool
        do {
            _ = try await reader.promptDraft(from: entry.id, selecting: [fileAttachment.id])
            fileDraftRejected = false
        } catch DSHShareInboxError.unsupportedAttachment { fileDraftRejected = true }
        let wrongSelectionRejected: Bool
        do {
            _ = try await reader.promptDraft(from: entry.id, selecting: [UUID()])
            wrongSelectionRejected = false
        } catch DSHShareInboxError.entryNotFound { wrongSelectionRejected = true }
        let collisionRejected: Bool
        do {
            try await reader.copyAttachment(fileAttachment.id, from: entry.id, to: workspace, path: "Shared Text.txt")
            collisionRejected = false
        } catch { collisionRejected = true }
        let intact = try await workspace.read("Shared Text.txt") == text
        try await reader.remove(entry.id)
        let removed = try await writer.list().allSatisfy { $0.id != entry.id }
        return ["groupAvailable": true, "invalidGroupBlocked": DSHShareInbox.availability(appGroup: "invalid") == .appGroupUnavailable,
                "publishedForSecondReader": listed && entry.attachments == attachments, "fileCopied": fileData == fixture,
                "selectedFileReferenceCopied": referenceData == fixture,
                "textCopied": text == Data("Synthetic text".utf8), "linkCopiedAsText": link == Data(fixtureLink.absoluteString.utf8),
                "destinationPreserved": collisionRejected && intact, "removed": removed,
                "orderedDraft": draftText == "\(fixtureLink.absoluteString)\n\nSynthetic text",
                "fileDraftRejected": fileDraftRejected, "wrongDraftSelectionRejected": wrongSelectionRejected]
    }
}

private struct PromptDraftView: View {
    @Environment(\.dismiss) private var dismiss
    @State var text: String

    var body: some View {
        NavigationStack {
            TextEditor(text: $text)
                .padding()
                .accessibilityLabel("Draft prompt")
                .navigationTitle("Draft")
                .toolbar {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close draft")
                }
        }
    }
}
