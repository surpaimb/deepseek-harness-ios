#if os(iOS)
import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Browse a host's workspace and copy documents through iOS Files.
@MainActor
public struct DSHWorkspaceFilesView: View {
    public enum Event: Equatable, Sendable {
        case imported(paths: [String], failed: Int)
        case exported(path: String)
        case cancelled
        case exportFailed(path: String)
    }

    private struct Selection {
        let path: String
        let entry: DSHWorkspaceEntry
    }

    private struct Picker: Identifiable {
        enum Purpose {
            case importing(directory: String)
            case exporting(Selection)
        }

        let id = UUID()
        let purpose: Purpose

        var importing: Bool {
            if case .importing = purpose { return true }
            return false
        }
    }

    private let workspace: DSHWorkspace
    private let maximumImportBytes: Int
    private let onEvent: @MainActor (Event) -> Void
    @State private var directory: String
    @State private var entries: [DSHWorkspaceEntry] = []
    @State private var picker: Picker?
    @State private var work: Task<Void, Never>?
    @State private var error: String?
    @State private var status: String?

    public init(workspace: DSHWorkspace, initialDirectory: String = "", maximumImportBytes: Int = 64 * 1024 * 1024,
                onEvent: @escaping @MainActor (Event) -> Void = { _ in }) {
        self.workspace = workspace
        self.maximumImportBytes = max(0, maximumImportBytes)
        self.onEvent = onEvent
        _directory = State(initialValue: initialDirectory)
    }

    public var body: some View {
        List {
            if let status { Label(status, systemImage: "checkmark.circle").foregroundStyle(.secondary) }
            if let error { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red) }
            if entries.isEmpty, error == nil { Label("暂无文件", systemImage: "folder").foregroundStyle(.secondary) }
            ForEach(entries, id: \.name) { entry in row(entry) }
        }
        .navigationTitle(directory.split(separator: "/").last.map(String.init) ?? "工作区文件")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                if !directory.isEmpty {
                    icon("上一级目录", symbol: "arrow.up") {
                        navigate(to: directory.split(separator: "/").dropLast().joined(separator: "/"))
                    }
                    .disabled(work != nil)
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                if work != nil {
                    icon("取消传输", symbol: "stop.circle") { work?.cancel() }
                } else {
                    icon("从 Files 导入", symbol: "square.and.arrow.down") {
                        error = nil
                        status = nil
                        picker = Picker(purpose: .importing(directory: directory))
                    }
                    .accessibilityIdentifier("dsh.workspace.files.import")
                }
            }
        }
        .task(id: directory) { await refresh() }
        .sheet(item: $picker) { choice in
            WorkspaceDocumentPicker(importing: choice.importing) { urls in
                picker = nil
                if let urls, !urls.isEmpty { transfer(choice, urls: urls) }
                else { onEvent(.cancelled) }
            }
            .interactiveDismissDisabled()
        }
        .onDisappear { work?.cancel() }
    }

    private func row(_ entry: DSHWorkspaceEntry) -> some View {
        HStack {
            Label(entry.name, systemImage: entry.kind == .directory ? "folder" : "doc")
            Spacer()
            if entry.kind == .directory {
                icon("打开 \(entry.name)", symbol: "chevron.right") { navigate(to: relativeName(entry.name, in: directory)) }
            } else {
                icon("导出 \(entry.name)", symbol: "square.and.arrow.up") {
                    error = nil
                    status = nil
                    let selected = Selection(path: relativeName(entry.name, in: directory), entry: entry)
                    picker = Picker(purpose: .exporting(selected))
                }
                .accessibilityIdentifier("dsh.workspace.files.export." + entry.name)
            }
        }
        .disabled(work != nil)
    }

    private func icon(_ label: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: symbol).labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.borderless)
    }

    private func relativeName(_ name: String, in folder: String) -> String { folder.isEmpty ? name : folder + "/" + name }

    private func navigate(to folder: String) {
        entries = []
        error = nil
        status = nil
        directory = folder
    }

    private func refresh() async {
        let selected = directory
        do {
            let found = try await workspace.list(selected)
            guard !Task.isCancelled, directory == selected else { return }
            entries = found.filter { $0.kind == .file || $0.kind == .directory }
        } catch is CancellationError {
            return
        } catch {
            if directory == selected { self.error = error.localizedDescription }
        }
    }

    private func transfer(_ picker: Picker, urls: [URL]) {
        guard work == nil else { return }
        work = Task {
            defer { work = nil }
            switch picker.purpose {
            case .importing(let folder):
                var imported: [String] = []
                var failed = 0
                for url in urls {
                    do {
                        try Task.checkCancellation()
                        let destination = relativeName(url.lastPathComponent, in: folder)
                        imported.append(try await workspace.importFile(from: url, to: destination, maxBytes: maximumImportBytes))
                    } catch is CancellationError {
                        break
                    } catch {
                        failed += 1
                        self.error = error.localizedDescription
                    }
                }
                if !imported.isEmpty { status = "已导入 \(imported.count) 个文件" }
                if Task.isCancelled, imported.isEmpty, failed == 0 { onEvent(.cancelled) }
                else { onEvent(.imported(paths: imported, failed: failed)) }
                await refresh()
            case .exporting(let selected):
                guard let folder = urls.first else { return }
                do {
                    try Task.checkCancellation()
                    _ = try await workspace.exportFile(selected.path, matching: selected.entry, to: folder)
                    status = "已导出 \(selected.entry.name)"
                    onEvent(.exported(path: selected.path))
                } catch is CancellationError {
                    onEvent(.cancelled)
                } catch {
                    self.error = error.localizedDescription
                    onEvent(.exportFailed(path: selected.path))
                }
            }
        }
    }
}

@MainActor
private struct WorkspaceDocumentPicker: UIViewControllerRepresentable {
    let importing: Bool
    let completion: @MainActor ([URL]?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: importing ? [.data] : [.folder], asCopy: false)
        picker.allowsMultipleSelection = importing
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private var completion: (@MainActor ([URL]?) -> Void)?

        init(completion: @escaping @MainActor ([URL]?) -> Void) { self.completion = completion }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finish(urls) }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish(nil) }

        private func finish(_ urls: [URL]?) {
            let callback = completion
            completion = nil
            callback?(urls)
        }
    }
}
#endif
