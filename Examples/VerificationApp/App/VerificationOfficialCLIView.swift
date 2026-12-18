#if canImport(DSHSwiftTermTerminal)
import DSHRuntime
import SwiftUI

@MainActor
struct VerificationOfficialCLIView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var diagnostic = DSHCLIDiagnostic.version
    @State private var output: String?
    @State private var error: String?
    @State private var available = false
    @State private var task = ""
    @State private var format = DSHHeadlessOutputFormat.text
    let client: DSHClient
    let canStart: Bool
    let lastResult: DSHHeadlessResult?
    let run: (String, DSHHeadlessOutputFormat) -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("诊断", selection: $diagnostic) {
                    Text("版本").tag(DSHCLIDiagnostic.version)
                    Text("帮助").tag(DSHCLIDiagnostic.help)
                    Text("默认配置").tag(DSHCLIDiagnostic.headlessDefaults)
                }
                .pickerStyle(.segmented)
                if let output {
                    ScrollView {
                        Text(output)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else if let error {
                    ContentUnavailableView("无法读取诊断", systemImage: "terminal", description: Text(error))
                } else {
                    ProgressView().frame(maxHeight: .infinity)
                }
            }
            .padding()
            .navigationTitle("DSH 命令行")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if let lastResult {
                        NavigationLink {
                            resultView(lastResult)
                        } label: {
                            Label("最近任务输出", systemImage: "doc.text").labelStyle(.iconOnly)
                        }
                    }
                    if available {
                        NavigationLink {
                            taskView
                        } label: {
                            Label("运行单次任务", systemImage: "play.circle").labelStyle(.iconOnly)
                        }
                        .disabled(!canStart)
                    }
                }
            }
            .task { available = (try? await client.officialHeadlessAvailable()) == true }
            .task(id: diagnostic) {
                output = nil
                error = nil
                do {
                    let response = try await client.readOfficialCLIDiagnostic(diagnostic)
                    if !Task.isCancelled { output = response }
                } catch {
                    if !Task.isCancelled { self.error = error.localizedDescription }
                }
            }
        }
    }

    private var taskView: some View {
        Form {
            TextField("任务", text: $task, axis: .vertical).lineLimit(3...8)
            Picker("输出", selection: $format) {
                Text("文本").tag(DSHHeadlessOutputFormat.text)
                Text("JSON").tag(DSHHeadlessOutputFormat.json)
            }
            Button("运行", systemImage: "play.fill") { run(task, format) }
                .disabled(task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || task.utf8.count > 16 * 1024)
        }
        .navigationTitle("单次任务")
    }

    private func resultView(_ result: DSHHeadlessResult) -> some View {
        Form {
            LabeledContent("退出码", value: String(result.exitCode))
            if !result.stdout.isEmpty {
                Section("标准输出") { Text(result.stdout).font(.body.monospaced()).textSelection(.enabled) }
            }
            if !result.stderr.isEmpty {
                Section("诊断输出") { Text(result.stderr).font(.body.monospaced()).textSelection(.enabled) }
            }
        }
        .navigationTitle("任务输出")
    }
}
#endif
