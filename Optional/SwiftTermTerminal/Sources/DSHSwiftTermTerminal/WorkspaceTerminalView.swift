#if os(iOS)
import SwiftUI

/// A terminal transcript with a native form for sending individual commands.
@MainActor
public struct DSHWorkspaceTerminalView: View {
    private struct Argument: Identifiable {
        let id = UUID()
        var text = ""
    }

    @ObservedObject private var controller: DSHWorkspaceTerminalController
    @State private var command = ""
    @State private var arguments = [Argument]()
    @State private var stdin = ""
    @State private var showsInput = false
    @State private var error: String?
    @FocusState private var focusedArgument: UUID?
    private let workspaceFiles: [String]

    public init(controller: DSHWorkspaceTerminalController, workspaceFiles: [String] = []) {
        self.controller = controller
        self.workspaceFiles = workspaceFiles
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TerminalTranscript(controller: controller)
                .frame(minHeight: 154, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            if let status = error ?? controller.status {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(error == nil ? Color.secondary : Color.red)
                    .accessibilityIdentifier("dsh.workspaceTerminal.status")
            }
            controls
            if showsInput {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach($arguments) { $argument in
                            HStack {
                                TextField("Argument", text: $argument.text)
                                    .textFieldStyle(.roundedBorder)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .submitLabel(.go)
                                    .focused($focusedArgument, equals: argument.id)
                                    .onSubmit(submit)
                                Button {
                                    arguments.removeAll { $0.id == argument.id }
                                } label: {
                                    Image(systemName: "minus.circle").frame(width: 44, height: 44)
                                }
                                .accessibilityLabel("Remove argument")
                            }
                        }
                        Button {
                            let argument = Argument()
                            arguments.append(argument)
                            focusedArgument = argument.id
                        } label: {
                            Label("Add argument", systemImage: "plus.circle")
                                .frame(minHeight: 44)
                        }
                        .disabled(arguments.count >= 64)
                        if command == "git" {
                            Text("Git uses the current workspace.").font(.footnote)
                        } else {
                            Text("Standard input").font(.footnote)
                            TextEditor(text: $stdin)
                                .font(.body.monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .frame(minHeight: 64)
                                .accessibilityLabel("Standard input")
                        }
                    }
                }
                .frame(maxHeight: 200)
                .disabled(controller.isRunning)
            }
        }
        .padding()
        .task { await connect() }
    }

    private var controls: some View {
        HStack {
            Picker("Command", selection: $command) {
                Text("Command").tag("")
                ForEach(controller.commands, id: \.self) { Text($0).tag($0) }
            }
            .accessibilityIdentifier("dsh.workspaceTerminal.command")
            .disabled(controller.isRunning || controller.commands.isEmpty)
            Spacer()
            if controller.commands.isEmpty && error != nil {
                Button { Task { await connect() } } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Reload commands")
            }
            Button { showsInput.toggle() } label: {
                Image(systemName: showsInput ? "keyboard.chevron.compact.down" : "keyboard")
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(showsInput ? "Hide command input" : "Show command input")
            Button { Task { await stop() } } label: {
                Image(systemName: "stop.circle").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Stop command")
            .accessibilityIdentifier("dsh.workspaceTerminal.stop")
            .disabled(!controller.isRunning)
            Button(action: submit) {
                Image(systemName: "play.circle.fill").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Run command")
            .accessibilityIdentifier("dsh.workspaceTerminal.run")
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(command.isEmpty || controller.isRunning)
        }
    }

    private func connect() async {
        do {
            error = nil
            if controller.commands.isEmpty { try await controller.loadCommands() }
            if !controller.commands.contains(command) { command = controller.commands.first ?? "" }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func submit() {
        guard !command.isEmpty, !controller.isRunning else { return }
        focusedArgument = nil
        let input = DSHWorkspaceTerminalInput(command: command, arguments: arguments.map(\.text),
                                              stdin: command == "git" ? "" : stdin,
                                              workspaceFiles: command == "git" ? [] : workspaceFiles)
        Task {
            do {
                error = nil
                try await controller.run(input)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func stop() async {
        do {
            _ = try await controller.cancel()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
#endif
