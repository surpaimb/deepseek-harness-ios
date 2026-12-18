import DSHRuntime
import SwiftUI
import UniformTypeIdentifiers

/// Native document selection and execution for the optional workspace Python runtime.
@MainActor
public struct DSHWorkspacePythonSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var selection: DSHWorkspacePython?
    @State private var input = ""
    @State private var output: DSHWorkspacePython.Result?
    @State private var notice: String?
    @State private var showingFiles = false
    @State private var importTask: Task<Void, Never>?
    @State private var runTask: Task<Void, Never>?

    private let workspace: DSHWorkspace
    private let installedIDNAWheel: DSHWorkspacePython.IDNAWheelProvider?
    private let installedWheels: DSHWorkspacePython.InstalledWheelProvider?
    private let onSelection: ((DSHWorkspacePython) -> Void)?

    public init(workspace: DSHWorkspace, selection: DSHWorkspacePython? = nil,
                installedIDNAWheel: DSHWorkspacePython.IDNAWheelProvider? = nil,
                installedWheels: DSHWorkspacePython.InstalledWheelProvider? = nil,
                onSelection: ((DSHWorkspacePython) -> Void)? = nil) {
        self.workspace = workspace
        self.installedIDNAWheel = installedIDNAWheel
        self.installedWheels = installedWheels
        self.onSelection = onSelection
        self._selection = State(initialValue: selection)
    }

    public var body: some View {
        NavigationStack {
            Form {
                scriptSection
                if let selection {
                    inputSection
                    if let output { outputSection(output) }
                    if let onSelection {
                        Section {
                            Button("用于 DSH", systemImage: "arrow.up.right.square") {
                                onSelection(selection)
                                dismiss()
                            }
                            .disabled(runTask != nil || importTask != nil)
                        } footer: {
                            Text("供 DSH 会话调用，运行遵循会话的工具审批设置。")
                        }
                    }
                }
                if let notice { Section { Label(notice, systemImage: "info.circle") } }
            }
            .navigationTitle("Python")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { controls }
            .fileImporter(isPresented: $showingFiles, allowedContentTypes: Self.sources, onCompletion: importScript)
            .onDisappear {
                importTask?.cancel()
                runTask?.cancel()
            }
        }
    }

    private static var sources: [UTType] { [UTType(filenameExtension: "py") ?? .plainText] }

    private var scriptSection: some View {
        Section {
            if let selection {
                Label(selection.filename, systemImage: "doc.text")
                DisclosureGroup("源码") { textPanel(selection.previewSource) }
            } else {
                Button("选择 .py 文件", systemImage: "folder") { showingFiles = true }
                    .disabled(importTask != nil)
            }
        }
    }

    private var inputSection: some View {
        Section("标准输入") {
            TextEditor(text: $input)
                .font(.system(.body, design: .monospaced))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .frame(minHeight: 90)
                .accessibilityLabel("Python 标准输入")
                .disabled(runTask != nil)
        }
    }

    private func outputSection(_ output: DSHWorkspacePython.Result) -> some View {
        Section("运行结果") {
            switch output.status {
            case .exited: Text("退出码 \(output.exitCode ?? -1)")
            case .timedOut: Text("运行超时")
            case .busy: Text("Python 正在运行另一项任务")
            case .failed: Text("Python 解释器未能完成运行")
            }
            if !output.stdout.isEmpty {
                DisclosureGroup(output.stdoutTruncated ? "标准输出（已截断）" : "标准输出") { textPanel(output.stdout) }
            }
            if !output.stderr.isEmpty {
                DisclosureGroup(output.stderrTruncated ? "标准错误（已截断）" : "标准错误") { textPanel(output.stderr) }
            }
        }
    }

    private func textPanel(_ text: String) -> some View {
        ScrollView([.horizontal, .vertical]) {
            Text(text)
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 220)
    }

    @ToolbarContentBuilder
    private var controls: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button { dismiss() } label: { Image(systemName: "xmark") }
                .accessibilityLabel("关闭 Python")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { showingFiles = true } label: { Image(systemName: "folder.badge.plus") }
                .accessibilityLabel("导入 Python 文件")
                .disabled(importTask != nil || runTask != nil)
            if let runTask {
                Button { runTask.cancel() } label: { Image(systemName: "stop.fill") }
                    .accessibilityLabel("停止运行 Python")
            } else {
                Button { execute() } label: { Image(systemName: "play.fill") }
                    .accessibilityLabel("运行 Python")
                    .disabled(selection == nil || importTask != nil)
            }
        }
    }

    private func importScript(_ result: Result<URL, any Error>) {
        notice = nil
        importTask = Task {
            defer { importTask = nil }
            do {
                let script = try await DSHWorkspacePython.importFile(from: result.get(), into: workspace)
                try Task.checkCancellation()
                selection = script
                output = nil
            } catch is CancellationError {
                return
            } catch {
                notice = error.localizedDescription
            }
        }
    }

    private func execute() {
        guard let selection else { return }
        let stdin = input
        output = nil
        notice = nil
        runTask = Task {
            defer { runTask = nil }
            do { output = try await selection.run(stdin: stdin, installedIDNAWheel: installedIDNAWheel, installedWheels: installedWheels) }
            catch is CancellationError { notice = "已停止运行" }
            catch { notice = error.localizedDescription }
        }
    }
}
