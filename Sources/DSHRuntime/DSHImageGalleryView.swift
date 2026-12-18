#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// An icon-first gallery for files generated in the host's current private workspace.
@MainActor
public struct DSHImageGalleryView: View {
    private let workspace: DSHWorkspace
    private let studioClient: DSHClient?
    private let onCanvasReferences: (([DSHImageAttachment]) throws -> Void)?
    private let onEdit: ((DSHWorkspaceImage) -> Void)?

    public init(workspace: DSHWorkspace, studioClient: DSHClient? = nil, onEdit: ((DSHWorkspaceImage) -> Void)? = nil) {
        self.init(workspace: workspace, studioClient: studioClient, onCanvasReferences: nil, onEdit: onEdit)
    }

    /// Receives explicitly selected canvas references for the host's current message draft.
    public init(workspace: DSHWorkspace, studioClient: DSHClient? = nil,
                onCanvasReferences: (([DSHImageAttachment]) throws -> Void)?,
                onEdit: ((DSHWorkspaceImage) -> Void)? = nil) {
        self.workspace = workspace
        self.studioClient = studioClient
        self.onCanvasReferences = onCanvasReferences
        self.onEdit = onEdit
    }

    public var body: some View {
        GalleryBrowser(workspace: workspace, studioClient: studioClient, onCanvasReferences: onCanvasReferences,
                       onEdit: onEdit).id(workspace.rootURL)
    }
}

private enum GalleryFilter: CaseIterable, Identifiable {
    case all, favorites, png, jpeg

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .all: return "All images"
        case .favorites: return "Favorites"
        case .png: return "PNG"
        case .jpeg: return "JPEG"
        }
    }
}

@MainActor
private struct GalleryBrowser: View {
    @Environment(\.dismiss) private var dismiss
    @State private var gallery: DSHWorkspaceImageGallery
    @State private var items: [DSHWorkspaceImage] = []
    @State private var favoriteIDs: Set<String> = []
    @State private var filter: GalleryFilter = .all
    @State private var loaded = false
    @State private var error: String?
    @State private var reloadToken = UUID()
    @State private var showingImporter = false
    @State private var importing = false
    @State private var archiveAvailable = false
    @State private var canvasReviewAvailable = false
    @State private var selectingImages = false
    @State private var selectedImages: [DSHWorkspaceImage] = []
    @State private var canvasSelection: CanvasSelection?
    @State private var showingProjects = false
    @State private var projectsLoaded = false
    @State private var projectReloadToken = UUID()
    @State private var projects: [DSHWorkspaceImageCanvasProject] = []
    @State private var projectToArchive: DSHWorkspaceImageCanvasProject?
    @State private var preparingArchive = false
    @State private var exportingArchive = false
    @State private var archive: DSHReviewedGalleryArchive?
    private let studioClient: DSHClient?
    private let onCanvasReferences: (([DSHImageAttachment]) throws -> Void)?
    private let onEdit: ((DSHWorkspaceImage) -> Void)?

    private struct CanvasSelection: Identifiable {
        let id = UUID()
        let source: DSHGalleryImageCanvas.Source
    }

    init(workspace: DSHWorkspace, studioClient: DSHClient?, onCanvasReferences: (([DSHImageAttachment]) throws -> Void)?,
         onEdit: ((DSHWorkspaceImage) -> Void)?) {
        _gallery = State(initialValue: DSHWorkspaceImageGallery(workspace: workspace))
        self.studioClient = studioClient
        self.onCanvasReferences = onCanvasReferences
        self.onEdit = onEdit
    }

    var body: some View {
        let visible = visibleImages
        NavigationView {
            ScrollView {
                if showingProjects {
                    canvasProjectList
                } else {
                    if loaded && visible.isEmpty {
                        emptyState
                    } else if !loaded {
                        ProgressView().padding(32)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 10)], spacing: 10) {
                        ForEach(visible) { item in
                            cell(item)
                                .accessibilityLabel(Text("Generated image \(item.modifiedAt, style: .date)"))
                                .accessibilityValue(favoriteIDs.contains(item.id) ? Text("Favorite") : Text(""))
                                .accessibilityIdentifier("image-gallery-item-\(item.name)")
                        }
                    }
                    .padding(.horizontal)
                    .padding(.bottom)
                }
            }
            .refreshable { await reloadVisibleContent() }
            .navigationTitle(galleryTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close gallery")
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    if !showingProjects {
                        Button { showingImporter = true } label: { Image(systemName: "plus") }
                            .accessibilityLabel("Import image")
                            .disabled(importing)
                    }
                    Button { Task { await reloadVisibleContent() } } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("Refresh gallery")
                    if !showingProjects {
                        filterMenu
                        Button { toggleSelectionMode() } label: {
                            Image(systemName: selectingImages ? "checkmark.circle.fill" : "checkmark.circle")
                        }
                        .accessibilityLabel(selectingImages ? "Cancel image selection" : "Select images")
                        .accessibilityAddTraits(selectingImages ? .isSelected : [])
                        .disabled(preparingArchive || (visible.isEmpty && !selectingImages))
                        if selectingImages {
                            Button { canvasSelection = .init(source: .images(selectedImages)) } label: {
                                Image(systemName: "square.on.square")
                            }
                            .accessibilityLabel("Compose image canvas")
                            .accessibilityHint("Choose one to eight images")
                            .accessibilityIdentifier("image-gallery-compose")
                            .disabled(selectedImages.isEmpty || selectedImages.count > DSHWorkspaceImageCanvas.maximumImages)
                        }
                        if selectingImages && archiveAvailable {
                            Button { Task { await prepareArchive() } } label: { Image(systemName: "archivebox") }
                                .accessibilityLabel("Export selected images as ZIP")
                                .disabled(selectedImages.isEmpty || preparingArchive)
                        }
                    }
                }
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        showingProjects.toggle()
                        Task { await reloadVisibleContent() }
                    } label: {
                        Image(systemName: showingProjects ? "photo.on.rectangle" : "folder")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel(showingProjects ? "Show generated images" : "Show saved canvases")
                    .accessibilityIdentifier("image-gallery-canvas-library")
                    .disabled(preparingArchive)
                }
            }
            .task { await reload() }
            .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.png, .jpeg]) { result in
                Task { await importSelection(result) }
            }
            .fileExporter(isPresented: $exportingArchive, document: archive.map { GalleryZIPDocument(data: $0.data) },
                          contentType: .zip, defaultFilename: archive.map { ($0.filename as NSString).deletingPathExtension }) { result in
                archive = nil
                if case .failure(let failure) = result { error = failure.localizedDescription }
            }
            .sheet(item: $canvasSelection) { selection in
                DSHGalleryImageCanvas(gallery: gallery, source: selection.source,
                                      studioClient: canvasReviewAvailable ? studioClient : nil,
                                      onReferenceSelection: canvasReferenceReceiver) {
                    selectingImages = false
                    selectedImages.removeAll()
                    Task { await reloadVisibleContent() }
                }
            }
            .alert("Gallery unavailable", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) { error = nil }
            } message: {
                if let error { Text(error) }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var canvasReferenceReceiver: (([DSHImageAttachment]) throws -> Void)? {
        guard let onCanvasReferences else { return nil }
        return { references in
            try onCanvasReferences(references)
            canvasSelection = nil
        }
    }

    private var galleryTitle: Text {
        if showingProjects { return Text("Saved canvases") }
        return selectingImages ? Text("\(selectedImages.count) selected") : Text("Generated images")
    }

    private var canvasProjectList: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            if !projectsLoaded {
                ProgressView().frame(maxWidth: .infinity).padding(32)
            } else if projects.isEmpty {
                Label("No saved canvases", systemImage: "folder").foregroundStyle(.secondary).padding(24)
            } else {
                ForEach(projects) { project in
                    HStack {
                        Button { canvasSelection = .init(source: .project(project)) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "square.on.square")
                                VStack(alignment: .leading) {
                                    Text(project.title).font(.headline)
                                    Text(project.modifiedAt, style: .date).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("image-gallery-canvas-project")
                        Button { projectToArchive = project } label: {
                            Image(systemName: "archivebox").frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel("Archive canvas \(project.title)")
                    }
                }
            }
        }
        .padding(.horizontal)
        .alert(item: $projectToArchive) { project in
            Alert(title: Text("Archive \(project.title)?"),
                  primaryButton: .destructive(Text("Archive")) { Task { await archiveProject(project) } },
                  secondaryButton: .cancel())
        }
    }

    private func reloadVisibleContent() async {
        if showingProjects { await reloadProjects() }
        else { await reload() }
    }

    private func reloadProjects() async {
        let token = UUID()
        projectReloadToken = token
        do {
            let updated = try await gallery.canvasProjects()
            try Task.checkCancellation()
            guard token == projectReloadToken else { return }
            projects = updated
            projectsLoaded = true
        } catch is CancellationError {
        } catch {
            guard token == projectReloadToken else { return }
            projectsLoaded = true
            self.error = error.localizedDescription
        }
    }

    private func archiveProject(_ project: DSHWorkspaceImageCanvasProject) async {
        do {
            try await gallery.archiveCanvasProject(project)
            await reloadProjects()
        } catch { self.error = error.localizedDescription }
    }

    private var visibleImages: [DSHWorkspaceImage] {
        switch filter {
        case .all: return items
        case .favorites: return items.filter { favoriteIDs.contains($0.id) }
        case .png: return items.filter { $0.mediaType == .png }
        case .jpeg: return items.filter { $0.mediaType == .jpeg }
        }
    }

    private var emptyState: some View {
        let title: LocalizedStringKey = switch filter {
        case .all: "No generated images"
        case .favorites: "No favorite images"
        case .png: "No PNG images"
        case .jpeg: "No JPEG images"
        }
        return Label(title, systemImage: filter == .favorites ? "star" : "photo.on.rectangle")
            .foregroundStyle(.secondary)
            .padding(32)
            .accessibilityIdentifier("image-gallery-empty")
    }

    private var filterMenu: some View {
        Menu {
            Picker("Filter images", selection: $filter) {
                ForEach(GalleryFilter.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        }
        .accessibilityLabel("Filter images")
        .accessibilityValue(Text(filter.title))
        .accessibilityIdentifier("image-gallery-filter")
        .disabled(selectingImages)
    }

    @ViewBuilder
    private func cell(_ item: DSHWorkspaceImage) -> some View {
        if selectingImages {
            let selected = selectedImages.contains(item)
            Button { toggle(item) } label: {
                GalleryThumbnail(gallery: gallery, item: item)
                    .overlay(alignment: .topTrailing) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected ? Color.accentColor : .primary)
                            .padding(6)
                            .background(.regularMaterial, in: Circle())
                            .padding(6)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .disabled(preparingArchive)
        } else {
            NavigationLink {
                GalleryPreview(gallery: gallery, item: item, onEdit: onEdit, onArchive: { removed in
                    reloadToken = UUID()
                    items.removeAll { $0.id == removed.id }
                    favoriteIDs.remove(removed.id)
                }, onEditedCopy: { Task { await reload() } }, favorite: favoriteBinding(for: item))
            } label: {
                GalleryThumbnail(gallery: gallery, item: item).overlay(alignment: .topTrailing) {
                    if favoriteIDs.contains(item.id) {
                        Image(systemName: "star.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(6)
                            .background(.regularMaterial, in: Circle())
                            .padding(6)
                            .accessibilityHidden(true)
                    }
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func favoriteBinding(for item: DSHWorkspaceImage) -> Binding<Bool> {
        Binding(get: { favoriteIDs.contains(item.id) }, set: { favorite in
            reloadToken = UUID()
            if favorite { favoriteIDs.insert(item.id) }
            else { favoriteIDs.remove(item.id) }
        })
    }

    private func toggleSelectionMode() {
        selectingImages.toggle()
        if !selectingImages { selectedImages.removeAll() }
    }

    private func toggle(_ item: DSHWorkspaceImage) {
        if let index = selectedImages.firstIndex(of: item) {
            selectedImages.remove(at: index)
            return
        }
        let total = selectedImages.reduce(item.byteCount) { $0 + $1.byteCount }
        guard selectedImages.count < DSHWorkspaceImageGallery.studioZIPImageLimit,
              total <= Int64(DSHWorkspaceImageGallery.studioZIPByteLimit) else {
            error = DSHReviewedGalleryArchiveError.invalidSelection.localizedDescription
            return
        }
        selectedImages.append(item)
    }

    private func prepareArchive() async {
        guard let studioClient, !preparingArchive else { return }
        preparingArchive = true
        defer { preparingArchive = false }
        do {
            archive = try await gallery.exportStudioZIP(selectedImages, using: studioClient)
            exportingArchive = true
        } catch is CancellationError {
        } catch { self.error = error.localizedDescription }
    }

    private func importSelection(_ result: Result<URL, Error>) async {
        guard !importing else { return }
        importing = true
        defer { importing = false }
        do {
            try await gallery.importImage(from: result.get())
            await reload()
        } catch is CancellationError {
        } catch { self.error = error.localizedDescription }
    }

    private func reload() async {
        let token = UUID()
        reloadToken = token
        do {
            let updated = try await gallery.entries()
            let favorites: Set<String>
            do { favorites = try await gallery.favoriteImageIDs(in: updated) }
            catch {
                try Task.checkCancellation()
                guard token == reloadToken else { return }
                self.error = error.localizedDescription
                favorites = []
            }
            try Task.checkCancellation()
            guard token == reloadToken else { return }
            items = updated
            favoriteIDs = favorites
            selectedImages.removeAll { !updated.contains($0) }
            loaded = true
            if let studioClient {
                let catalog = try? await studioClient.bundledPlugins()
                guard token == reloadToken else { return }
                archiveAvailable = catalog?.plugins.contains { $0.enabled && $0.galleryZIPAvailable == true } ?? false
                canvasReviewAvailable = catalog?.plugins.contains { $0.enabled && $0.canvasSnapshotAvailable == true } ?? false
            }
        } catch is CancellationError {
        } catch {
            guard token == reloadToken else { return }
            loaded = true
            self.error = error.localizedDescription
        }
    }
}

private struct GalleryZIPDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.zip]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

private struct GalleryThumbnail: View {
    let gallery: DSHWorkspaceImageGallery
    let item: DSHWorkspaceImage
    @State private var image: CGImage?

    var body: some View {
        Rectangle()
            .fill(Color(uiColor: .secondarySystemBackground))
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    GeometryReader { geometry in
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                    }
                } else {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
            .accessibilityHidden(true)
            .task(id: item) {
                image = nil
                image = try? await gallery.thumbnail(for: item)
            }
    }
}

@MainActor
private struct GalleryPreview: View {
    @Environment(\.dismiss) private var dismiss
    let gallery: DSHWorkspaceImageGallery
    let item: DSHWorkspaceImage
    let onEdit: ((DSHWorkspaceImage) -> Void)?
    let onArchive: (DSHWorkspaceImage) -> Void
    let onEditedCopy: () -> Void
    @Binding var favorite: Bool
    @State private var preview: DSHWorkspaceImagePreview?
    @State private var sharing: GalleryShareFile?
    @State private var preparingShare = false
    @State private var confirmingRemoval = false
    @State private var archiving = false
    @State private var savingFavorite = false
    @State private var previewFailed = false
    @State private var editingLocally = false
    @State private var copyWaiting = false
    @State private var copySaved = false
    @State private var error: String?

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground)
            if let preview {
                Image(preview.image, scale: 1, label: Text("Generated image preview"))
                    .resizable()
                    .scaledToFit()
                    .accessibilityIdentifier("image-gallery-preview")
            } else if previewFailed {
                Label("Preview unavailable", systemImage: "exclamationmark.triangle")
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Image")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button { Task { await toggleFavorite() } } label: { Image(systemName: favorite ? "star.fill" : "star") }
                    .accessibilityLabel(favorite ? "Remove from favorites" : "Add to favorites")
                    .accessibilityAddTraits(favorite ? .isSelected : [])
                    .accessibilityIdentifier("image-gallery-favorite")
                    .disabled(preview == nil || savingFavorite || archiving)
                Button { editingLocally = true } label: { Image(systemName: "crop.rotate") }
                    .accessibilityLabel("Rotate or flip a copy")
                    .accessibilityIdentifier("image-gallery-local-edit")
                    .disabled(preview == nil || archiving)
                if let onEdit {
                    Button { onEdit(item) } label: { Image(systemName: "slider.horizontal.3") }
                        .accessibilityLabel("Edit image")
                        .disabled(preview == nil || archiving)
                }
                Button { Task { await prepareShare() } } label: { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("Share or export image")
                    .disabled(preview == nil || archiving || preparingShare)
                Button(role: .destructive) { confirmingRemoval = true } label: { Image(systemName: "trash") }
                    .accessibilityLabel("Remove from gallery")
                    .accessibilityIdentifier("image-gallery-remove")
                    .disabled(archiving || savingFavorite)
            }
        }
        .task {
            do { preview = try await gallery.preview(for: item) }
            catch is CancellationError {}
            catch {
                previewFailed = true
                self.error = error.localizedDescription
            }
        }
        .confirmationDialog("Remove this image from the gallery?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button("Remove from gallery", role: .destructive) { Task { await archive() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The image moves to the private workspace archive.")
        }
        .sheet(item: $sharing) { file in
            GalleryActivitySheet(file: file)
        }
        .sheet(isPresented: $editingLocally, onDismiss: finishLocalEdit) {
            if let preview {
                DSHGalleryLocalImageEditor(original: preview.image, save: { transform in
                    _ = try await gallery.saveEditedCopy(of: item, transform: transform)
                }, onSaved: { copyWaiting = true })
            }
        }
        .alert(copySaved ? "Edited copy saved" : "Image unavailable", isPresented: Binding(
            get: { copySaved || error != nil }, set: { if !$0 { copySaved = false; error = nil } }
        )) {
            Button("OK", role: .cancel) {
                copySaved = false
                error = nil
            }
        } message: {
            if let error { Text(error) }
        }
    }

    private func finishLocalEdit() {
        guard copyWaiting else { return }
        copyWaiting = false
        copySaved = true
        onEditedCopy()
    }

    private func prepareShare() async {
        guard let preview, sharing == nil, !preparingShare else { return }
        preparingShare = true
        defer { preparingShare = false }
        do {
            let name = item.name
            sharing = try await Task.detached(priority: .utility) {
                try GalleryShareFile(data: preview.originalData, name: name)
            }.value
        } catch { self.error = error.localizedDescription }
    }

    private func toggleFavorite() async {
        guard !savingFavorite, !archiving else { return }
        savingFavorite = true
        defer { savingFavorite = false }
        let selected = !favorite
        do {
            try await gallery.setFavorite(selected, for: item)
            favorite = selected
        } catch is CancellationError {
        } catch { self.error = error.localizedDescription }
    }

    private func archive() async {
        guard !archiving else { return }
        archiving = true
        defer { archiving = false }
        do {
            try await gallery.archive(item)
            onArchive(item)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

private final class GalleryShareFile: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    private let directory: URL

    init(data: Data, name: String) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("DSHImageShare-\(id.uuidString)", isDirectory: true)
        url = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do { try data.write(to: url, options: [.atomic, .completeFileProtection]) }
        catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

private struct GalleryActivitySheet: UIViewControllerRepresentable {
    let file: GalleryShareFile

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let activity = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
        activity.popoverPresentationController?.sourceView = activity.view
        return activity
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
