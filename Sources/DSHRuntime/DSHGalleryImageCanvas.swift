#if os(iOS)
import SwiftUI
import UIKit

@MainActor
struct DSHGalleryImageCanvas: View {
    enum Source {
        case images([DSHWorkspaceImage])
        case project(DSHWorkspaceImageCanvasProject)
    }

    @Environment(\.dismiss) private var dismiss
    let gallery: DSHWorkspaceImageGallery
    let source: Source
    let studioClient: DSHClient?
    let onReferenceSelection: (([DSHImageAttachment]) throws -> Void)?
    let onSaved: () -> Void

    @State private var canvas = DSHWorkspaceImageCanvas(images: [])
    @State private var selectedID: UUID?
    @State private var referenceIDs: Set<UUID>?
    @State private var past: [[DSHWorkspaceImageCanvas.Layer]] = []
    @State private var future: [[DSHWorkspaceImageCanvas.Layer]] = []
    @State private var drawing = false
    @State private var ink: [CGPoint] = []
    @State private var offset = CGSize.zero
    @State private var showingNote = false
    @State private var note = ""
    @State private var editingNote = false
    @State private var showingProjectName = false
    @State private var projectName = ""
    @State private var pendingProjectName: String?
    @State private var working = false
    @State private var loading = true
    @State private var notice: Notice?

    private struct Notice: Identifiable {
        let id = UUID()
        let title: String
        let text: String
    }

    private var selection: Int? { canvas.layers.firstIndex { $0.id == selectedID } }
    private var canAddLayer: Bool { canvas.layers.count < DSHWorkspaceImageCanvas.maximumLayers }

    var body: some View {
        NavigationView {
            VStack(spacing: 12) {
                if loading {
                    ProgressView().frame(maxHeight: .infinity)
                } else {
                    stage
                    layerList
                    if let referenceIDs {
                        referenceOperations(referenceIDs)
                    } else {
                        operations
                    }
                }
            }
            .padding()
            .navigationTitle(referenceIDs == nil ? (project?.title ?? "Image canvas") : "Choose reference layers")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close canvas")
                        .disabled(working)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { undo() } label: { Image(systemName: "arrow.uturn.backward") }
                        .accessibilityLabel("Undo canvas edit")
                        .disabled(working || past.isEmpty || referenceIDs != nil)
                    Button { redo() } label: { Image(systemName: "arrow.uturn.forward") }
                        .accessibilityLabel("Redo canvas edit")
                        .disabled(working || future.isEmpty || referenceIDs != nil)
                    Button { Task { await save() } } label: { Image(systemName: "checkmark") }
                        .accessibilityLabel("Save canvas copy")
                        .accessibilityIdentifier("image-canvas-save")
                        .disabled(working || canvas.layers.isEmpty || referenceIDs != nil)
                }
            }
            .task { await load() }
            .sheet(isPresented: $showingNote) { noteEditor }
            .sheet(isPresented: $showingProjectName, onDismiss: saveNamedProject) { projectNameEditor }
            .alert(item: $notice) { item in
                Alert(title: Text(item.title), message: Text(item.text), dismissButton: .default(Text("OK")))
            }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(working)
    }

    private var stage: some View {
        GeometryReader { geometry in
            let edge = min(geometry.size.width, geometry.size.height)
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemBackground))
                if let image = try? preview().render(edge: 480, selectedLayers: referenceIDs) {
                    Image(decorative: image, scale: 1).resizable()
                }
                if referenceIDs == nil, !drawing, let selection {
                    let bounds = canvas.layers[selection].moved(by: offset).bounds(edge: edge)
                    Rectangle()
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
                        .frame(width: bounds.width, height: bounds.height)
                        .position(x: bounds.midX, y: bounds.midY)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: edge, height: edge)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: drawing ? 0 : 3)
                .onChanged { updateGesture($0, edge: edge) }
                .onEnded { _ in finishGesture() })
            .accessibilityElement()
            .accessibilityLabel("Image canvas")
            .accessibilityValue(positionDescription)
            .accessibilityIdentifier("image-canvas-stage")
            .accessibilityAction(named: Text("Move selected layer left")) { move(by: CGSize(width: -0.05, height: 0)) }
            .accessibilityAction(named: Text("Move selected layer right")) { move(by: CGSize(width: 0.05, height: 0)) }
            .accessibilityAction(named: Text("Move selected layer up")) { move(by: CGSize(width: 0, height: -0.05)) }
            .accessibilityAction(named: Text("Move selected layer down")) { move(by: CGSize(width: 0, height: 0.05)) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .disabled(working)
    }

    private var layerList: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(Array(canvas.layers.enumerated()), id: \.element.id) { index, layer in
                    let selected = referenceIDs?.contains(layer.id) ?? (layer.id == selectedID)
                    Button {
                        selectLayer(layer.id)
                    } label: {
                        Image(systemName: layerSymbol(layer))
                            .frame(width: 44, height: 44)
                            .background(selected ? Color.accentColor.opacity(0.2) : Color(uiColor: .secondarySystemBackground),
                                        in: RoundedRectangle(cornerRadius: 8))
                            .overlay(alignment: .bottomTrailing) {
                                if referenceIDs != nil, selected {
                                    Image(systemName: "checkmark.circle.fill").font(.caption2).padding(3)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .disabled(working)
                    .accessibilityLabel(layerLabel(layer, index: index))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("image-canvas-layer-\(index)")
                }
            }
        }
        .disabled(working)
    }

    private var operations: some View {
        HStack {
            action(drawing ? "pencil.circle.fill" : "pencil.circle", drawing ? "Stop drawing" : "Draw stroke",
                   disabled: !drawing && !canAddLayer) { drawing.toggle() }
            action("text.badge.plus", "Add canvas note", disabled: !canAddLayer) { openNote(editing: false) }
            Button { saveEditableCanvas() } label: {
                Image(systemName: "tray.and.arrow.down").frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("Save editable canvas")
            .accessibilityIdentifier("image-canvas-save-project")
            .disabled(working || canvas.layers.isEmpty)
            .contextMenu {
                if project != nil {
                    Button { nameProject() } label: { Label("Save editable copy", systemImage: "plus.square.on.square") }
                }
            }
            Menu {
                Button { openNote(editing: true) } label: { Label("Edit note", systemImage: "pencil") }
                    .disabled(!selectedIsNote)
                Button { resize(by: 0.12) } label: { Label("Increase layer size", systemImage: "plus.magnifyingglass") }
                Button { resize(by: -0.12) } label: { Label("Decrease layer size", systemImage: "minus.magnifyingglass") }
                Button { bringToFront() } label: { Label("Bring layer to front", systemImage: "square.on.square") }
                Button(role: .destructive) { removeSelection() } label: { Label("Remove layer", systemImage: "trash") }
            } label: {
                Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("Selected layer options")
            .disabled(selection == nil || working)
            if studioClient != nil {
                action("viewfinder", "Review selected layer locally", disabled: selection == nil) {
                    Task { await review() }
                }
            }
            if working {
                ProgressView()
            } else if onReferenceSelection != nil {
                action("paperclip", "Choose reference layers", disabled: canvas.layers.isEmpty) {
                    drawing = false
                    referenceIDs = []
                }
            }
        }
        .buttonStyle(.borderless)
    }

    private func selectLayer(_ id: UUID) {
        if var referenceIDs {
            if referenceIDs.remove(id) == nil { referenceIDs.insert(id) }
            self.referenceIDs = referenceIDs
        } else {
            selectedID = id
            drawing = false
        }
    }

    private func referenceOperations(_ ids: Set<UUID>) -> some View {
        HStack {
            action("xmark.circle", "Cancel reference selection", disabled: false) {
                referenceIDs = nil
            }
            Button {
                Task { await attach(separate: false) }
            } label: {
                Label("One image", systemImage: "paperclip").frame(minHeight: 44)
            }
            .accessibilityLabel("Add as one image")
            .disabled(working || ids.isEmpty)
            Button {
                Task { await attach(separate: true) }
            } label: {
                Label("Separate", systemImage: "square.on.square").frame(minHeight: 44)
            }
            .accessibilityLabel("Add as separate images")
            .disabled(working || ids.count < 2 || ids.count > DSHImageAttachment.maximumPromptCount)
            if working { ProgressView() }
        }
        .buttonStyle(.borderless)
    }

    private func action(_ symbol: String, _ label: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(label)
        .disabled(disabled || working)
    }

    private func layerSymbol(_ layer: DSHWorkspaceImageCanvas.Layer) -> String {
        switch layer.content {
        case .image: return "photo"
        case .note: return "note.text"
        case .ink: return "scribble"
        }
    }

    private func layerLabel(_ layer: DSHWorkspaceImageCanvas.Layer, index: Int) -> String {
        switch layer.content {
        case .image: return "Image layer \(index + 1)"
        case .note: return "Note layer \(index + 1)"
        case .ink: return "Drawing layer \(index + 1)"
        }
    }

    private var positionDescription: String {
        if let referenceIDs { return "\(referenceIDs.count) reference layers selected" }
        guard let selection, !drawing else { return "" }
        let center = canvas.layers[selection].center
        return "\(Int((center.x * 100).rounded()))% across, \(Int((center.y * 100).rounded()))% down"
    }

    private var selectedIsNote: Bool {
        guard let selection else { return false }
        if case .note = canvas.layers[selection].content { return true }
        return false
    }

    private var noteEditor: some View {
        NavigationView {
            Form {
                TextField("Note", text: $note)
                    .accessibilityIdentifier("image-canvas-note")
            }
            .navigationTitle(editingNote ? "Edit canvas note" : "Add canvas note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showingNote = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { commitNote() }
                        .disabled(DSHWorkspaceImageCanvas.Layer.note(note) == nil)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var project: DSHWorkspaceImageCanvasProject? {
        if case .project(let project) = source { return project }
        return nil
    }

    private var projectNameEditor: some View {
        NavigationView {
            Form {
                TextField("Name", text: $projectName)
                    .accessibilityIdentifier("image-canvas-project-name")
            }
            .navigationTitle("Save editable canvas")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showingProjectName = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        pendingProjectName = projectName
                        showingProjectName = false
                    }
                    .disabled(DSHWorkspaceImageCanvasProject.validatedTitle(projectName) == nil)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func nameProject() {
        projectName = ""
        showingProjectName = true
    }

    private func saveEditableCanvas() {
        if let project {
            Task { await saveProject(updating: project) }
        } else {
            nameProject()
        }
    }

    private func saveNamedProject() {
        guard let name = pendingProjectName else { return }
        pendingProjectName = nil
        Task { await saveProject(named: name) }
    }

    private func preview() -> DSHWorkspaceImageCanvas {
        var preview = canvas
        if drawing, let stroke = DSHWorkspaceImageCanvas.Layer.ink(ink) {
            preview.layers.append(stroke)
        } else if let selection {
            preview.layers[selection] = preview.layers[selection].moved(by: offset)
        }
        return preview
    }

    private func updateGesture(_ value: DragGesture.Value, edge: CGFloat) {
        guard edge > 0, !working, referenceIDs == nil else { return }
        if drawing {
            guard canAddLayer, ink.count < DSHWorkspaceImageCanvas.maximumStrokePoints else { return }
            let point = CGPoint(x: min(1, max(0, value.location.x / edge)),
                                y: min(1, max(0, value.location.y / edge)))
            if point != ink.last { ink.append(point) }
        } else {
            offset = CGSize(width: value.translation.width / edge, height: value.translation.height / edge)
        }
    }

    private func finishGesture() {
        defer {
            ink.removeAll()
            offset = .zero
        }
        if drawing, canAddLayer, let layer = DSHWorkspaceImageCanvas.Layer.ink(ink) {
            commit(canvas.layers + [layer])
            selectedID = layer.id
        } else if !drawing, offset != .zero {
            move(by: offset)
        }
    }

    private func move(by delta: CGSize) {
        guard let selection, !drawing, !working, referenceIDs == nil else { return }
        var changed = canvas.layers
        changed[selection] = changed[selection].moved(by: delta)
        commit(changed)
    }

    private func resize(by change: CGFloat) {
        guard let selection else { return }
        var changed = canvas.layers
        changed[selection] = changed[selection].resized(by: change)
        commit(changed)
    }

    private func bringToFront() {
        guard let selection, selection != canvas.layers.indices.last else { return }
        var changed = canvas.layers
        let layer = changed.remove(at: selection)
        changed.append(layer)
        commit(changed)
    }

    private func removeSelection() {
        guard let selection else { return }
        var changed = canvas.layers
        changed.remove(at: selection)
        commit(changed)
    }

    private func openNote(editing: Bool) {
        editingNote = editing
        if editing, let selection, case .note(let text) = canvas.layers[selection].content {
            note = text
        } else {
            note = ""
        }
        showingNote = true
    }

    private func commitNote() {
        guard let layer = DSHWorkspaceImageCanvas.Layer.note(note) else { return }
        var changed = canvas.layers
        if editingNote, let selection {
            changed[selection].content = layer.content
        } else {
            guard canAddLayer else { return }
            changed.append(layer)
            selectedID = layer.id
        }
        drawing = false
        commit(changed)
        showingNote = false
    }

    private func commit(_ layers: [DSHWorkspaceImageCanvas.Layer]) {
        if past.count == 16 { past.removeFirst() }
        past.append(canvas.layers)
        future.removeAll()
        replaceLayers(layers)
    }

    private func replaceLayers(_ layers: [DSHWorkspaceImageCanvas.Layer]) {
        canvas.layers = layers
        if selection == nil { selectedID = layers.last?.id }
    }

    private func undo() {
        guard let previous = past.popLast() else { return }
        future.append(canvas.layers)
        replaceLayers(previous)
    }

    private func redo() {
        guard let next = future.popLast() else { return }
        past.append(canvas.layers)
        replaceLayers(next)
    }

    private func load() async {
        defer { loading = false }
        do {
            switch source {
            case .images(let images): canvas = try await gallery.prepareCanvas(from: images)
            case .project(let project): canvas = try await gallery.openCanvasProject(project)
            }
            selectedID = canvas.layers.last?.id
        } catch is CancellationError {
        } catch { showError(error) }
    }

    private func saveProject(updating project: DSHWorkspaceImageCanvasProject? = nil, named name: String? = nil) async {
        guard !working else { return }
        working = true
        defer { working = false }
        do {
            if let project {
                try await gallery.updateCanvasProject(project, with: canvas)
            } else if let name {
                try await gallery.saveCanvasProject(canvas, title: name)
            }
            onSaved()
            dismiss()
        } catch is CancellationError {
        } catch { showError(error) }
    }

    private func save() async {
        guard !working else { return }
        working = true
        defer { working = false }
        do {
            try await gallery.saveCanvasCopy(canvas)
            onSaved()
            dismiss()
        } catch is CancellationError {
        } catch { showError(error) }
    }

    private func review() async {
        guard let studioClient, let selection, !working else { return }
        working = true
        defer { working = false }
        do {
            let snapshot = try canvas.reviewSnapshot(for: canvas.layers[selection])
            let result = try await studioClient.inspectBundledImageCanvas(snapshot)
            notice = .init(title: "Canvas layer reviewed", text: result.digest)
        } catch is CancellationError {
        } catch { showError(error) }
    }

    private func attach(separate: Bool) async {
        guard !working, let referenceIDs, let onReferenceSelection else { return }
        working = true
        defer { working = false }
        let snapshot = canvas
        do {
            let references = try await Task.detached(priority: .userInitiated) {
                try snapshot.promptReferences(for: referenceIDs, separate: separate)
            }.value
            try Task.checkCancellation()
            guard self.referenceIDs == referenceIDs else { return }
            try onReferenceSelection(references)
        } catch is CancellationError {
        } catch {
            if self.referenceIDs == referenceIDs { showError(error) }
        }
    }

    private func showError(_ error: Error) {
        notice = .init(title: "Canvas unavailable", text: error.localizedDescription)
    }
}
#endif
