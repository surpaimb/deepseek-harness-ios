import DSHRuntime
import SwiftUI

@MainActor
struct BrowserSessionSmoke: View {
    let port: Int
    @State private var browser: NativeBrowser?
    @State private var workspace: DSHWorkspace?
    @State private var form: CheckedContinuation<Bool, Never>?
    @State private var status = ""
    @State private var working = false

    var body: some View {
        VStack {
            if let browser, let workspace {
                BrowserSurface(surface: browser.contentView).frame(height: 300)
                if form != nil {
                    Button("Approve fixture sign-in") { answer(true) }
                    Button("Decline fixture sign-in") { answer(false) }
                }
                Button("Check session downloads") { Task { await verify(browser, workspace: workspace) } }
                    .disabled(working || form != nil)
            }
            if !status.isEmpty { Text(status).accessibilityIdentifier("browser-session-result") }
        }
        .task {
            do { try await load() }
            catch { status = error.localizedDescription }
        }
        .onDisappear { answer(false) }
    }

    static func port(arguments: [String]) -> Int? {
        guard let index = arguments.firstIndex(of: "--dsh-browser-session-ui"), index + 1 < arguments.count else { return nil }
        return Int(arguments[index + 1])
    }

    private func load() async throws {
        let address = try fixtureURL()
        let files = try DSHWorkspace(id: "browser-session-\(UUID().uuidString)")
        let page = try await NativeBrowser.open(allowedOrigins: [address], approveForm: { request in
            guard request.actionURL.path == "/browser-session-signin" else { return false }
            return await withCheckedContinuation { form = $0 }
        })
        page.showsActivityFeedback = false
        try page.navigate(to: address.appendingPathComponent("browser-session-signin"))
        browser = page
        workspace = files
    }

    private func answer(_ allowed: Bool) {
        let pending = form
        form = nil
        pending?.resume(returning: allowed)
    }

    private func fixtureURL() throws -> URL {
        guard let address = URL(string: "http://127.0.0.1:\(port)") else { throw NativeBrowserError.invalidOrigins }
        return address
    }

    private func verify(_ browser: NativeBrowser, workspace: DSHWorkspace) async {
        working = true
        defer { working = false }
        var phase = "listing links"
        do {
            let links = try await browser.readDownloadLinks()
            guard let file = links.first(where: { $0.filename == "session.txt" }),
                  let redirect = links.first(where: { $0.filename == "redirect.txt" }),
                  let oversized = links.first(where: { $0.filename == "oversized.dat" }),
                  let unbounded = links.first(where: { $0.filename == "unknown-size.dat" }) else {
                throw Failure("Missing authenticated fixture links")
            }
            phase = "independent download"
            do {
                _ = try await browser.download(file, to: workspace) { _ in true }
                throw Failure("A separate request used the browser cookie")
            } catch NativeBrowserError.fileTransferFailed {}
            phase = "declined download"
            do {
                _ = try await browser.download(file, to: workspace, authentication: .browserSession) { _ in false }
                throw Failure("The signed-in download ignored refusal")
            } catch NativeBrowserError.interactionDenied {}
            phase = "approved browser-session download"
            let output = try await browser.download(file, to: workspace, authentication: .browserSession) { preview in
                preview.authentication == .browserSession && preview.filename == "session.txt"
            }
            let bytes = try await workspace.read(output.path, maxBytes: 1_024)
            guard bytes == Data("Exact browser-session resource".utf8), output.byteCount == bytes.count else {
                throw Failure("Unexpected authenticated download bytes")
            }
            for (link, expected) in [(redirect, NativeBrowserError.fileTransferFailed), (oversized, .fileTransferTooLarge)] {
                phase = link.filename
                do {
                    _ = try await browser.download(link, to: workspace, authentication: .browserSession) { _ in true }
                    throw Failure("An invalid authenticated download was published")
                } catch let error as NativeBrowserError where error == expected {}
            }
            phase = "chunked browser-session download"
            let chunked = try await browser.download(unbounded, to: workspace, authentication: .browserSession) { _ in true }
            let chunkedBytes = try await workspace.read(chunked.path, maxBytes: 1_024)
            guard chunkedBytes == Data("Size unavailable".utf8), chunked.byteCount == chunkedBytes.count else {
                throw Failure("Unexpected chunked download bytes")
            }
            phase = "checking fixture requests"
            let directory = try await workspace.list("browser-downloads")
            let fixture = try await requestCounts()
            guard directory.count == 2, fixture == ["signIn": 1, "authorized": 1, "denied": 1, "redirected": 0,
                                                    "oversized": 1, "unbounded": 1] else {
                throw Failure("Unexpected request or output after denial or redirect")
            }
            status = "Browser-session download checks passed"
        } catch {
            let counts = (try? await requestCounts()) ?? [:]
            status = "\(phase) – \(error.localizedDescription) (auth \(counts["authorized", default: 0]), denied \(counts["denied", default: 0]), oversized \(counts["oversized", default: 0]))"
        }
    }

    private func requestCounts() async throws -> [String: Int] {
        let (data, _) = try await URLSession.shared.data(from: try fixtureURL().appendingPathComponent("browser-session-counts"))
        return try JSONDecoder().decode([String: Int].self, from: data)
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }
}
