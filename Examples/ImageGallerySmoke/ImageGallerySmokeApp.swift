import DSHRuntime
import SwiftUI

@main
struct ImageGallerySmokeApp: App {
    @State private var workspace: DSHWorkspace?
    @State private var editSelection: DSHWorkspaceImage?
    @State private var error: String?
    @State private var paintsMask = false
    @State private var appliedMask = false
    private let imagePath = "generated-images/3a568884-0889-47a1-9b03-83136b73b9ab.png"

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 0) {
                if let workspace {
                    if ProcessInfo.processInfo.environment["DSH_GALLERY_MASK_FIXTURE"] == "1" {
                        Button("Open mask canvas") { paintsMask = true }
                        if appliedMask { Label("Mask applied", systemImage: "checkmark") }
                    } else {
                        DSHImageGalleryView(workspace: workspace) { editSelection = $0 }
                    }
                } else if let error {
                    Text(error)
                } else {
                    ProgressView()
                }
                if let editSelection {
                    Text(editSelection.relativePath).accessibilityIdentifier("gallery-edit-selection")
                }
            }
            .task { await setUp() }
            .sheet(isPresented: $paintsMask) {
                if let workspace {
                    DSHImageMaskCanvas(workspace: workspace, sourcePath: imagePath) { appliedMask = $0.hasMask }
                }
            }
        }
    }

    private func setUp() async {
        guard workspace == nil else { return }
        do {
            let id = ProcessInfo.processInfo.environment["DSH_GALLERY_FIXTURE_ID"] ?? UUID().uuidString
            let store = try DSHWorkspace(id: ".gallery-smoke-\(id)")
            if try await !store.list().contains(where: { $0.name == "seeded" }) {
                let size = CGSize(width: 640, height: 480)
                let fixture = UIGraphicsImageRenderer(size: size).image { context in
                    UIColor.systemIndigo.setFill()
                    context.fill(CGRect(origin: .zero, size: size))
                    UIColor.systemYellow.setFill()
                    context.fill(CGRect(x: 150, y: 160, width: 160, height: 90))
                }
                guard let data = fixture.pngData() else { throw CocoaError(.fileWriteUnknown) }
                try await store.createDirectory("generated-images")
                try await store.write(data, to: imagePath)
                if ProcessInfo.processInfo.environment["DSH_GALLERY_TWO_IMAGES"] == "1",
                   let jpeg = fixture.jpegData(compressionQuality: 0.85) {
                    try await store.write(jpeg, to: "generated-images/c6f75720-7ab0-4356-9384-3263c89145b0.jpg")
                }
                try await store.write(Data(), to: "seeded")
            }
            workspace = store
        } catch { self.error = error.localizedDescription }
    }
}
