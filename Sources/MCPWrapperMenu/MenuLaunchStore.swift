#if os(macOS)
import Darwin
import Foundation
import MCPHTTPWrapperCore

struct MenuLaunchStore {
    struct Settings: Codable {
        let port: String
        let endpoint: String
        let configPath: String?
        let configDigest: String?
    }

    let url: URL

    init(url: URL) {
        self.url = url.standardizedFileURL
    }

    func load() throws -> Settings? {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return nil
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue,
              permissions & 0o077 == 0 else {
            throw WrapperError("Launch settings must be an owner-private regular file.")
        }
        return try JSONDecoder().decode(Settings.self, from: Data(contentsOf: url))
    }

    func save(_ settings: Settings) throws {
        let manager = FileManager.default
        let parent = url.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let staging = parent.appendingPathComponent(".launch-settings-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent("settings.json")
        try JSONEncoder().encode(settings).write(to: temporary, options: .withoutOverwriting)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        guard rename(temporary.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func digest(_ data: Data) -> String {
        Configuration.digest(of: data)
    }
}
#endif
