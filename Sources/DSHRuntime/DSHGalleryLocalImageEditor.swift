#if os(iOS)
import SwiftUI

@MainActor
struct DSHGalleryLocalImageEditor: View {
    @Environment(\.dismiss) private var dismiss
    let original: CGImage
    let save: (DSHWorkspaceImageTransform) async throws -> Void
    let onSaved: () -> Void
    @State private var transform = DSHWorkspaceImageTransform()
    @State private var renderedOrientation = DSHWorkspaceImageTransform()
    @State private var orientedImage: CGImage?
    @State private var adjustingCrop = false
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        NavigationView {
            VStack(spacing: 16) {
                imagePreview
                HStack(spacing: 4) {
                    adjustment(.rotateLeft, icon: "rotate.left", title: "Rotate left")
                    adjustment(.rotateRight, icon: "rotate.right", title: "Rotate right")
                    adjustment(.flipHorizontal, icon: "arrow.left.and.right", title: "Flip horizontally")
                    adjustment(.flipVertical, icon: "arrow.up.and.down", title: "Flip vertically")
                    Button { adjustingCrop.toggle() } label: {
                        toolIcon("crop").foregroundStyle(adjustingCrop ? Color.accentColor : .primary)
                    }
                    .accessibilityLabel(adjustingCrop ? "Preview cropped image" : "Adjust crop")
                    .accessibilityIdentifier("image-gallery-crop")
                    .accessibilityAddTraits(adjustingCrop ? .isSelected : [])
                    .disabled(saving || !previewIsCurrent)
                    Button { transform = .init() } label: {
                        toolIcon("arrow.counterclockwise")
                    }
                    .accessibilityLabel("Reset edits")
                    .disabled(saving || transform.isIdentity)
                }
                .buttonStyle(.borderless)
                .padding(.bottom, 8)
            }
            .padding(.horizontal)
            .navigationTitle("Edit copy")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Cancel editing")
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving { ProgressView().accessibilityLabel("Saving copy") }
                    else {
                        Button { Task { await saveCopy() } } label: { Image(systemName: "checkmark") }
                            .accessibilityLabel("Save edited copy")
                            .accessibilityIdentifier("image-gallery-save-copy")
                            .disabled(transform.isIdentity || !previewIsCurrent)
                    }
                }
            }
            .task(id: orientation) { await renderPreview(with: orientation) }
            .alert("Edit unavailable", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) { error = nil }
            } message: {
                if let error { Text(error) }
            }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(saving)
    }

    private var orientation: DSHWorkspaceImageTransform { transform.cropped(to: nil) }

    private var previewIsCurrent: Bool { renderedOrientation == orientation }

    @ViewBuilder
    private var imagePreview: some View {
        let image = orientedImage ?? original
        if adjustingCrop && previewIsCurrent {
            DSHGalleryCropOverlay(image: image, crop: Binding(
                get: { transform.crop ?? .fullImage }, set: { transform = transform.cropped(to: $0) }
            ))
            .allowsHitTesting(!saving)
        } else {
            let crop = adjustingCrop ? nil : transform.crop
            let displayed = (try? crop?.extract(from: image)) ?? image
            Image(displayed, scale: 1, label: Text("Local edit preview"))
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("image-gallery-local-preview")
        }
    }

    private func adjustment(_ action: DSHWorkspaceImageTransform.Adjustment, icon: String, title: LocalizedStringKey) -> some View {
        Button { transform = transform.applying(action) } label: {
            toolIcon(icon)
        }
        .accessibilityLabel(Text(title))
        .disabled(saving)
    }

    private func toolIcon(_ icon: String) -> some View {
        Image(systemName: icon)
            .frame(width: 44, height: 44)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }

    private func renderPreview(with requested: DSHWorkspaceImageTransform) async {
        do {
            let input = original
            let result = try await Task.detached(priority: .userInitiated) { try requested.render(input) }.value
            try Task.checkCancellation()
            orientedImage = result
            renderedOrientation = requested
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func saveCopy() async {
        let requested = transform
        guard !saving, !requested.isIdentity, previewIsCurrent else { return }
        saving = true
        defer { saving = false }
        do {
            try await save(requested)
            onSaved()
            dismiss()
        } catch is CancellationError {
        } catch { self.error = error.localizedDescription }
    }
}
#endif
