import Foundation
import Logging
import MCP
#if canImport(System)
import System
#else
import SystemPackage
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Cleanup runs independently of the cancelled timer, including external cancellation.
func bounded<T: Sendable>(
    seconds: UInt64,
    cancel: @escaping @Sendable () async -> Void,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withTaskCancellationHandler {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                await cancel()
                throw WrapperError("Downstream operation timed out after \(seconds) seconds.")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    } onCancel: {
        Task { await cancel() }
    }
}

/// Owns one process, its pipe handles and client. The pool owns call admission,
/// and OutboundFrameTransport serializes SDK writes, including notifications.
actor Downstream: PoolWorker {
    let name: String
    private let process: Process
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private let client: Client
    private let transport: ToolPayloadTransport
    private var stopped = false
    private var cleanup: Task<Void, Never>?

    init(name: String, lane: String = "primary", configuration: ServerConfiguration, logger: Logger) throws {
        self.name = name
        let parent = ProcessInfo.processInfo.environment
        let environment = ChildEnvironment.make(parent: parent, overrides: configuration.env)
        let process = Process()
        self.process = process
        process.executableURL = try Self.executable(configuration.command, environment: environment, cwd: configuration.cwd)
        process.arguments = configuration.args
        process.environment = environment
        process.currentDirectoryURL = configuration.cwd
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let client = Client(name: "mcp-http-wrapper", version: "1.0.0")
        self.client = client
        // SDK logging is intentionally disabled: some SDK warning messages contain raw protocol data.
        self.transport = ToolPayloadTransport(OutboundFrameTransport(StdioTransport(
            input: FileDescriptor(rawValue: output.fileHandleForReading.fileDescriptor),
            output: FileDescriptor(rawValue: input.fileHandleForWriting.fileDescriptor))))
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            // Child stderr is untrusted and may contain tool payloads or credentials. Drain it, log only size.
            logger.notice("Downstream stderr captured (payload redacted)", metadata: ["server": "\(name)", "process": "\(lane)", "bytes": "\(data.count)"])
        }
        process.terminationHandler = { _ in Task { await client.disconnect() } }
        var launched = false
        do {
            try process.run()
            launched = true
            try input.fileHandleForReading.close()
            try output.fileHandleForWriting.close()
            try errors.fileHandleForWriting.close()
        } catch {
            errors.fileHandleForReading.readabilityHandler = nil
            for handle in [input.fileHandleForReading, input.fileHandleForWriting,
                           output.fileHandleForReading, output.fileHandleForWriting,
                           errors.fileHandleForReading, errors.fileHandleForWriting] { try? handle.close() }
            if launched {
                if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                process.waitUntilExit()
            }
            throw WrapperError("Cannot launch server '\(name)'; verify command, executable permissions and cwd.")
        }
        logger.info("Started downstream", metadata: ["server": "\(name)", "process": "\(lane)", "pid": "\(process.processIdentifier)"])
    }

    private static func executable(_ command: String, environment: [String: String], cwd: URL?) throws -> URL {
        if command.contains("/") {
            return URL(fileURLWithPath: command, relativeTo: cwd ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)).standardizedFileURL
        }
        for directory in (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":", omittingEmptySubsequences: false) {
            let base = URL(fileURLWithPath: directory.isEmpty ? "." : String(directory), relativeTo: cwd)
            let candidate = base.appendingPathComponent(command).standardizedFileURL
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
               !isDirectory.boolValue, FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        throw WrapperError("Command '\(command)' was not found in the child's PATH; use an absolute executable path.")
    }

    func discover() async throws -> [Tool] {
        guard !stopped else { throw CancellationError() }
        _ = try await bounded(seconds: 30, cancel: { [client] in await client.disconnect() }) { [client, transport] in
            try await client.connect(transport: transport)
        }
        return try await ToolDiscovery.allPages { [client] cursor in
            try await bounded(seconds: 30, cancel: { [client] in await client.disconnect() }) { try await client.listTools(cursor: cursor) }
        }
    }

    func isHealthy() async -> Bool {
        guard !stopped, process.isRunning else { return false }
        return await transport.isHealthy()
    }

    func call(_ parameters: CallTool.Parameters, timeoutSeconds: UInt64 = 60,
              sendBy: ContinuousClock.Instant? = nil,
              onSent: @escaping @Sendable () async -> Void = {}) async throws -> ToolCallResult {
        try Task.checkCancellation()
        guard !stopped, process.isRunning else { throw PoolError.unavailable }
        let request = ProxyCallTool.request(parameters)
        let cancellation = PendingCancellation(client: client, id: request.id, sendBy: sendBy, onSent: onSent)
        await transport.track(request.id, cancellation: cancellation)
        do {
            let result = try await bounded(seconds: timeoutSeconds, cancel: { await cancellation.cancel() }) { [client] in
                try Task.checkCancellation()
                let context = try await client.send(request)
                // A response or disconnect can resolve the SDK context before
                // the transport returns. Keep tracking until the send settles.
                await cancellation.waitForSend()
                return try await context.value
            }
            await transport.untrack(request.id)
            return result
        } catch {
            await transport.untrack(request.id)
            throw error
        }
    }

    func stop() async {
        if let cleanup { await cleanup.value; return }
        stopped = true
        let cleanup = Task { [client, transport, process, input, output, errors] in
            await client.disconnect()
            await transport.disconnect()
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            // Allow cooperative exit, then kill an unresponsive subprocess and always reap it.
            for _ in 0..<100 {
                if !process.isRunning { break }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            await Task.detached { process.waitUntilExit() }.value
            process.terminationHandler = nil
            errors.fileHandleForReading.readabilityHandler = nil
            try? output.fileHandleForReading.close()
            try? errors.fileHandleForReading.close()
        }
        self.cleanup = cleanup
        await cleanup.value
    }
}
