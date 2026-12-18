import DSHRuntime
import SwiftUI

@MainActor
struct BrowserUploadSmoke: View {
    let port: Int
    @State private var browser: NativeBrowser?
    @State private var request: CheckedContinuation<URL?, Never>?
    @State private var fixture: URL?
    @State private var error: String?

    var body: some View {
        VStack {
            if let browser {
                BrowserSurface(surface: browser.contentView).frame(height: 300)
                if request != nil {
                    Button("Approve fixture file") { complete(fixture) }
                    Button("Cancel fixture selection") { complete(nil) }
                }
            }
            if let error { Text(error) }
        }
        .task {
            do { try await load() }
            catch { self.error = error.localizedDescription }
        }
        .onDisappear { complete(nil) }
    }

    static func port(arguments: [String]) -> Int? {
        guard let index = arguments.firstIndex(of: "--dsh-browser-upload-ui"), index + 1 < arguments.count else { return nil }
        return Int(arguments[index + 1])
    }

    private func load() async throws {
        guard #available(iOS 18.4, *), let origin = URL(string: "http://127.0.0.1:\(port)") else {
            throw NativeBrowserError.invalidOrigins
        }
        let workspace = try DSHWorkspace(id: "browser-upload-\(UUID().uuidString)")
        try await workspace.write(Data("Exact selected fixture payload".utf8), to: "selected.txt")
        fixture = workspace.rootURL.appendingPathComponent("selected.txt")
        let page = try await NativeBrowser.open(allowedOrigins: [origin], uploadAccess: .init(workspace: workspace) { _ in
            await withCheckedContinuation { request = $0 }
        })
        page.showsActivityFeedback = false
        try page.navigate(to: origin.appendingPathComponent("browser-upload-ui"))
        browser = page
    }

    private func complete(_ selection: URL?) {
        let pending = request
        request = nil
        pending?.resume(returning: selection)
    }
}

struct BrowserSurface: UIViewRepresentable {
    let surface: UIView
    func makeUIView(context: Context) -> UIView { surface }
    func updateUIView(_ view: UIView, context: Context) {}
}
