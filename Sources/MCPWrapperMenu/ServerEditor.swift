#if os(macOS)
import MCPHTTPWrapperCore
import SwiftUI

struct ServerDraft: Identifiable {
    struct Row: Identifiable {
        let id = UUID()
        var key = ""
        var value = ""
    }

    let id = UUID()
    let originalName: String?
    var name: String
    var command: String
    var cwd: String
    var arguments: [Row]
    var environment: [Row]
    var groups: [Row]
    var maxProcesses: String
    var queueLimit: String
    var queueWaitSeconds: String
    var scaleDelay: String

    init(name: String? = nil, entry: ServerEntry = ServerEntry()) {
        originalName = name
        self.name = name ?? ""
        command = entry.command
        cwd = entry.cwd ?? ""
        arguments = (entry.args ?? []).map { Row(value: $0) }
        environment = (entry.env ?? [:]).sorted { $0.key < $1.key }.map { Row(key: $0.key, value: $0.value) }
        groups = (entry.toolProcesses ?? []).map { Row(value: $0.joined(separator: " ")) }
        maxProcesses = entry.maxProcesses.map(String.init) ?? ""
        queueLimit = entry.queueLimit.map(String.init) ?? ""
        queueWaitSeconds = entry.queueWaitSeconds.map(String.init) ?? ""
        scaleDelay = entry.scaleUpDelayMilliseconds.map(String.init) ?? ""
    }

    func entry() throws -> ServerEntry {
        guard !name.isEmpty, name.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
            || (48...57).contains($0) || [45, 46, 95].contains($0) }) else {
            throw WrapperError("Enter a server name using ASCII letters, digits, periods, hyphens or underscores.")
        }
        var variables: [String: String] = [:]
        for row in environment {
            guard variables[row.key] == nil else { throw WrapperError("Environment variable names must be unique.") }
            variables[row.key] = row.value
        }
        return try ServerEntry(
            command: command, args: arguments.isEmpty ? nil : arguments.map(\.value),
            env: variables.isEmpty ? nil : variables, cwd: cwd.isEmpty ? nil : cwd,
            toolProcesses: groups.isEmpty ? nil : groups.map { $0.value.split(whereSeparator: \.isWhitespace).map(String.init) },
            maxProcesses: number(maxProcesses, label: "Maximum processes"), queueLimit: number(queueLimit, label: "Queue limit"),
            queueWaitSeconds: number(queueWaitSeconds, label: "Wait deadline"),
            scaleUpDelayMilliseconds: number(scaleDelay, label: "Scale-up delay"))
    }

    private func number(_ text: String, label: String) throws -> Int? {
        guard !text.isEmpty else { return nil }
        guard let value = Int(text) else { throw WrapperError("\(label) must be a whole number or left blank for the default.") }
        return value
    }
}

struct ServerEditor: View {
    @State private var draft: ServerDraft
    @State private var error: String?
    @FocusState private var nameFocused: Bool
    let apply: (ServerDraft) throws -> Void
    let cancel: () -> Void

    init(draft: ServerDraft, apply: @escaping (ServerDraft) throws -> Void, cancel: @escaping () -> Void) {
        _draft = State(initialValue: draft)
        self.apply = apply
        self.cancel = cancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(draft.originalName == nil ? "Add Stdio Server" : "Edit Stdio Server")
                .font(.title2.bold()).padding()
            Divider()
            Form {
                Section("Process") {
                    TextField("Server name", text: $draft.name).focused($nameFocused)
                    TextField("Executable", text: $draft.command, prompt: Text("Absolute path or name on PATH"))
                    TextField("Working directory", text: $draft.cwd, prompt: Text("Optional; relative to config"))
                }
                Section("FIFO and Workers") {
                    TextField("Maximum processes", text: $draft.maxProcesses, prompt: Text("\(1 + draft.groups.count)"))
                    TextField("Max queued calls per pool", text: $draft.queueLimit, prompt: Text("64"))
                    TextField("Queue deadline (seconds)", text: $draft.queueWaitSeconds, prompt: Text("30"))
                    TextField("Scale-up delay (ms)", text: $draft.scaleDelay, prompt: Text("250"))
                    Text(draft.name == "xcode"
                         ? "Xcode must use one process, with no dedicated workers."
                         : "The cap includes the primary and all dedicated workers. Only enable parallelism for servers safe to run in multiple processes.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                DisclosureGroup("Arguments (\(draft.arguments.count))") {
                    ForEach($draft.arguments) { $row in
                        HStack {
                            TextField("Argument", text: $row.value)
                            removeButton("Remove argument") { draft.arguments.removeAll { $0.id == row.id } }
                        }
                    }
                    Button { draft.arguments.append(.init()) } label: { Label("Add argument", systemImage: "plus") }
                }
                DisclosureGroup("Environment Variables (\(draft.environment.count))") {
                    ForEach($draft.environment) { $row in
                        HStack {
                            TextField("Variable name", text: $row.key)
                            SecureField("Value", text: $row.value)
                            removeButton("Remove environment variable") { draft.environment.removeAll { $0.id == row.id } }
                        }
                    }
                    Button { draft.environment.append(.init()) } label: { Label("Add variable", systemImage: "plus") }
                }
                Section {
                    ForEach($draft.groups) { $row in
                        HStack {
                            TextField("Native tool names", text: $row.value, prompt: Text("run_doctor get_job_stats"))
                            removeButton("Remove dedicated process") { draft.groups.removeAll { $0.id == row.id } }
                        }
                    }
                    Button { draft.groups.append(.init()) } label: { Label("Add dedicated process", systemImage: "plus") }
                        .disabled(draft.groups.count >= 8 || draft.name == "xcode")
                } header: {
                    Text("Dedicated Tool Processes")
                } footer: {
                    Text("One process per row. Separate exact native names with spaces. Each row has its own queue and does not fall back to the general pool.")
                }
            }
            .formStyle(.grouped)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.caption) }
                HStack {
                    Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Apply to Draft") {
                        do { try apply(draft) }
                        catch { self.error = MenuModel.message(error) }
                    }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
            }.padding()
        }
        .task { if draft.originalName == nil { nameFocused = true } }
    }

    private func removeButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: action) { Image(systemName: "minus.circle") }
            .buttonStyle(.borderless).accessibilityLabel(label).help(label)
    }
}
#endif
