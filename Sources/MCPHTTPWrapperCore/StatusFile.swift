import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct StatusFile: Sendable {
    private struct Snapshot: Encodable {
        let pid: Int32
        let ready: Bool
        let pools: [PoolStatus]
    }

    /// The caller dedicates this destination to this process for its entire lifetime.
    let path: String

    func publish(pools: [PoolStatus]) throws {
        let data = try JSONEncoder().encode(Snapshot(pid: getpid(), ready: true, pools: pools))
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent().path
        var template = Array((directory + "/.mcp-wrapper-status.XXXXXX").utf8CString)
        let descriptor = mkstemp(&template)
        guard descriptor >= 0 else { throw WrapperError("Cannot create wrapper status file.") }
        let temporaryPath = String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        defer { _ = unlink(temporaryPath) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard fchmod(descriptor, 0o600) == 0 else { throw WrapperError("Cannot set wrapper status permissions.") }
        try handle.write(contentsOf: data)
        try handle.close()
        guard rename(temporaryPath, path) == 0 else { throw WrapperError("Cannot publish wrapper status file.") }
    }

    func remove() { _ = unlink(path) }
}
