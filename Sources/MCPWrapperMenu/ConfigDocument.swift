#if os(macOS)
import Darwin
import Foundation
import MCPHTTPWrapperCore

struct ServerEntry: Codable, Equatable {
    var command = ""
    var args: [String]?
    var env: [String: String]?
    var cwd: String?
    var toolProcesses: [[String]]?
    var maxProcesses: Int?
    var queueLimit: Int?
    var queueWaitSeconds: Int?
    var scaleUpDelayMilliseconds: Int?
}

struct ConfigDocument: Codable, Equatable {
    var mcpServers: [String: ServerEntry] = [:]

    static func decode(_ data: Data, at url: URL) throws -> Self {
        _ = try Configuration.parse(data, relativeTo: url.deletingLastPathComponent())
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func encoded(at url: URL) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(self)
        data.append(0x0A)
        _ = try Self.decode(data, at: url)
        return data
    }
}

struct ConfigFile {
    let url: URL
    private(set) var original: Data?

    static func open(_ chosen: URL) throws -> (Self, ConfigDocument) {
        let url = chosen.standardizedFileURL
        let data = try read(url)
        return (Self(url: url, original: data), try ConfigDocument.decode(data, at: url))
    }

    static func new(_ chosen: URL) throws -> Self {
        let url = chosen.standardizedFileURL
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw WrapperError("Choose a new filename; existing configurations are opened, not replaced.")
        }
        return Self(url: url, original: nil)
    }

    func verifyUnchanged() throws {
        guard let original, try Self.read(url) == original else {
            throw WrapperError("The configuration changed on disk. Reopen it before saving or starting.")
        }
    }

    mutating func save(_ document: ConfigDocument) throws {
        let data = try document.encoded(at: url)
        let parent = url.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(".mcp-wrapper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent("config.json")
        try data.write(to: temporary, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        if original != nil {
            try verifyUnchanged()
            guard rename(temporary.path, url.path) == 0 else { throw Self.ioError() }
        } else {
            // Same directory filesystem, no-overwrite publication even if the name appeared after selection.
            guard link(temporary.path, url.path) == 0 else { throw Self.ioError() }
        }
        let written = try Self.read(url)
        guard written == data else { throw WrapperError("The saved configuration changed before it could be verified.") }
        original = written
    }

    private static func read(_ url: URL) throws -> Data {
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true,
              (properties.fileSize ?? Int.max) <= 4 * 1024 * 1024 else {
            throw WrapperError("Choose a regular JSON configuration file no larger than 4 MiB.")
        }
        return try Data(contentsOf: url)
    }

    private static func ioError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
#endif
