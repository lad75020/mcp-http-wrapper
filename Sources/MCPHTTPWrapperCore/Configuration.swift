import Foundation

public struct WrapperError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

public struct ServerConfiguration: Sendable, Equatable {
    public let command: String
    public let args: [String]
    public let env: [String: String]
    public let cwd: URL?
    public let toolProcesses: [[String]]

    init(command: String, args: [String], env: [String: String], cwd: URL?, toolProcesses: [[String]] = []) {
        self.command = command
        self.args = args
        self.env = env
        self.cwd = cwd
        self.toolProcesses = toolProcesses
    }
}

public struct Configuration: Sendable {
    public let servers: [String: ServerConfiguration]

    public static func load(path: String) throws -> Configuration {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch { throw WrapperError("Cannot read config at \(url.path); check that the file exists and is readable.") }
        return try parse(data, relativeTo: url.deletingLastPathComponent())
    }

    public static func parse(_ data: Data, relativeTo directory: URL) throws -> Configuration {
        let json: Any
        do { json = try JSONSerialization.jsonObject(with: data) }
        catch { throw WrapperError("Config is not valid JSON: \(error.localizedDescription)") }
        guard let root = json as? [String: Any], Set(root.keys) == ["mcpServers"],
              let entries = root["mcpServers"] as? [String: Any], !entries.isEmpty else {
            throw WrapperError("Config must contain only a nonempty 'mcpServers' object keyed by server name.")
        }
        var servers: [String: ServerConfiguration] = [:]
        for name in entries.keys.sorted() {
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw WrapperError("mcpServers contains an empty server name.")
            }
            guard let entry = entries[name] as? [String: Any] else {
                throw WrapperError("Server '\(name)' must be an object.")
            }
            let unknown = Set(entry.keys).subtracting(["command", "args", "env", "cwd", "toolProcesses"])
            guard unknown.isEmpty else {
                throw WrapperError("Server '\(name)' has unknown fields: \(unknown.sorted().joined(separator: ", ")).")
            }
            guard let command = entry["command"] as? String,
                  !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !command.contains("\0") else {
                throw WrapperError("Server '\(name)' requires a nonempty string 'command' without NUL characters.")
            }
            guard entry["args"] == nil || entry["args"] is [String],
                  entry["env"] == nil || entry["env"] is [String: String] else {
                throw WrapperError("Server '\(name)': 'args' must be an array of strings and 'env' an object of string values.")
            }
            let args = entry["args"] as? [String] ?? []
            let env = entry["env"] as? [String: String] ?? [:]
            guard !args.contains(where: { $0.contains("\0") }),
                  env.allSatisfy({ !$0.key.isEmpty && !$0.key.contains("=") && !$0.key.contains("\0") && !$0.value.contains("\0") }) else {
                throw WrapperError("Server '\(name)': args/env contain NUL characters or an invalid environment variable name.")
            }
            var cwd: URL?
            if let raw = entry["cwd"] {
                guard let value = raw as? String, !value.isEmpty, !value.contains("\0") else {
                    throw WrapperError("Server '\(name)': 'cwd' must be a nonempty path string.")
                }
                cwd = URL(fileURLWithPath: value, relativeTo: directory).standardizedFileURL
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: cwd!.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                    throw WrapperError("Server '\(name)': cwd directory does not exist: \(cwd!.path)")
                }
            }
            let toolProcesses = try parseToolProcesses(entry["toolProcesses"], server: name)
            servers[name] = ServerConfiguration(command: command, args: args, env: env, cwd: cwd,
                                                toolProcesses: toolProcesses)
        }
        return Configuration(servers: servers)
    }

    private static func parseToolProcesses(_ raw: Any?, server: String) throws -> [[String]] {
        guard let raw else { return [] }
        guard let groups = raw as? [[String]], groups.count <= 8, groups.allSatisfy({ !$0.isEmpty }) else {
            throw WrapperError("Server '\(server)': 'toolProcesses' must be an array of up to eight nonempty tool-name arrays.")
        }
        var seen: Set<String> = []
        for name in groups.joined() {
            guard !name.isEmpty, name.utf8.count <= 128, name.utf8.allSatisfy({
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
                    || [45, 46, 95].contains($0)
            }) else {
                throw WrapperError("Server '\(server)': 'toolProcesses' requires exact native MCP tool names (ASCII letters, digits, underscores, hyphens or dots).")
            }
            guard seen.insert(name).inserted else {
                throw WrapperError("Server '\(server)': 'toolProcesses' assigns native tool '\(name)' more than once.")
            }
        }
        return groups
    }
}

public enum ChildEnvironment {
    public static func make(parent: [String: String], overrides: [String: String]) -> [String: String] {
        let baseline: Set<String> = ["PATH", "HOME", "USER", "LANG", "LC_ALL", "TERM", "SHELL", "TMPDIR"]
        return parent.filter { baseline.contains($0.key) || $0.key.hasPrefix("XDG_") }
            .merging(overrides) { _, configured in configured }
    }
}
