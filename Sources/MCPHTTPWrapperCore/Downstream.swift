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

/// Owns one process, its pipe handles and client. Calls are serialized across
/// suspension points; OutboundFrameTransport also serializes SDK notification writes.
actor Downstream {
    let name: String
    private let lane: String
    private let process: Process
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private let client: Client
    private let transport: ToolPayloadTransport
    private let latencyLogger: Logger?
    private var stopped = false
    private var busy = false
    private var activeTool: String?
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }
    private var waiters: [Waiter] = []
    private var cleanup: Task<Void, Never>?

    init(name: String, lane: String = "primary", configuration: ServerConfiguration, logger: Logger) throws {
        self.name = name
        self.lane = lane
        let parent = ProcessInfo.processInfo.environment
        self.latencyLogger = parent["MCP_WRAPPER_TRACE_LATENCY"] == "1" ? logger : nil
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
        do {
            try process.run()
            try input.fileHandleForReading.close()
            try output.fileHandleForWriting.close()
            try errors.fileHandleForWriting.close()
        } catch {
            errors.fileHandleForReading.readabilityHandler = nil
            for handle in [input.fileHandleForReading, input.fileHandleForWriting,
                           output.fileHandleForReading, output.fileHandleForWriting,
                           errors.fileHandleForReading, errors.fileHandleForWriting] { try? handle.close() }
            if process.isRunning { process.terminate(); process.waitUntilExit() }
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

    private func acquire() async throws {
        try Task.checkCancellation()
        if !busy { busy = true; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // Covers cancellation before the handler's actor hop can run.
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { waiters.append(Waiter(id: id, continuation: continuation)) }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func release() {
        if waiters.isEmpty { busy = false }
        else { waiters.removeFirst().continuation.resume() }
    }

    func call(_ parameters: CallTool.Parameters, timeoutSeconds: UInt64 = 60) async throws -> ToolCallResult {
        let queuedAt = latencyLogger.map { _ in ContinuousClock.now }
        let queuedBehind = activeTool
        let queueDepth = waiters.count
        var acquiredAt: ContinuousClock.Instant?
        var outcome = "failed"
        defer {
            if let latencyLogger, let queuedAt {
                let end = ContinuousClock.now
                let start = acquiredAt ?? end
                latencyLogger.info("Call latency", metadata: [
                    "server": "\(name)", "process": "\(lane)", "tool": "\(parameters.name)",
                    "queued_behind": "\(queuedBehind ?? "none")", "queue_depth": "\(queueDepth)",
                    "queue_ms": "\(Self.milliseconds(queuedAt.duration(to: start)))",
                    "downstream_ms": "\(Self.milliseconds(start.duration(to: end)))",
                    "outcome": "\(Task.isCancelled ? "cancelled" : outcome)",
                ])
            }
        }
        try await acquire()
        if latencyLogger != nil {
            acquiredAt = ContinuousClock.now
            activeTool = parameters.name
        }
        defer { activeTool = nil; release() }
        try Task.checkCancellation()
        guard !stopped, process.isRunning else { throw WrapperError("Downstream is no longer running.") }
        let request = ProxyCallTool.request(parameters)
        let cancellation = PendingCancellation(client: client, id: request.id)
        await transport.track(request.id, cancellation: cancellation)
        do {
            let result = try await bounded(seconds: timeoutSeconds, cancel: { await cancellation.cancel() }) { [client] in
                try Task.checkCancellation()
                let context = try await client.send(request)
                return try await context.value
            }
            await transport.untrack(request.id)
            outcome = "response"
            return result
        } catch {
            await transport.untrack(request.id)
            throw error
        }
    }

    private static func milliseconds(_ duration: Duration) -> Int64 {
        let components = duration.components
        return components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000
    }

    func stop() async {
        if let cleanup { await cleanup.value; return }
        stopped = true
        let cleanup = Task { [client, process, input, output, errors] in
            await client.disconnect()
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

actor DownstreamManager {
    private var children: [String: [Downstream]] = [:]
    private var dedicated: [String: [String: Downstream]] = [:]
    private var stopping = false

    static func toolTimeoutSeconds(server: String, nativeTool: String) -> UInt64 {
        server == "xcode" && nativeTool == "RunSomeTests" ? 180 : 60
    }

    func start(configuration: Configuration, logger: Logger) async throws -> ToolRouter {
        var discovered: [(server: String, tools: [Tool])] = []
        do {
            for name in configuration.servers.keys.sorted() {
                let config = configuration.servers[name]!
                let (_, tools) = try await startChild(server: name, lane: "primary", configuration: config, logger: logger)
                discovered.append((name, tools))
                let byName = Dictionary(grouping: tools, by: \.name)
                for (offset, group) in config.toolProcesses.enumerated() {
                    let lane = "dedicated-\(offset + 1)"
                    for native in group where byName[native]?.count != 1 {
                        throw WrapperError("Server '\(name)': 'toolProcesses' requires exactly one primary descriptor for native tool '\(native)'.")
                    }
                    let (child, advertised) = try await startChild(server: name, lane: lane, configuration: config, logger: logger)
                    let workerTools = Dictionary(grouping: advertised, by: \.name)
                    for native in group {
                        guard workerTools[native] == byName[native] else {
                            throw WrapperError("Server '\(name)' process '\(lane)' must advertise the same descriptor for native tool '\(native)' as the primary process.")
                        }
                        dedicated[name, default: [:]][native] = child
                    }
                }
            }
            let registry = try ToolRegistry(discovered: discovered)
            return ToolRouter(registry: registry) { [self] name, parameters in
                try await self.call(server: name, parameters: parameters)
            }
        } catch {
            await stop()
            throw error
        }
    }

    private func startChild(server: String, lane: String, configuration: ServerConfiguration,
                            logger: Logger) async throws -> (Downstream, [Tool]) {
        guard !stopping else { throw CancellationError() }
        let child: Downstream
        do {
            child = try Downstream(name: server, lane: lane, configuration: configuration, logger: logger)
        } catch let error as WrapperError {
            throw WrapperError("Server '\(server)' process '\(lane)' startup failed: \(error.description)")
        }
        children[server, default: []].append(child)
        let tools: [Tool]
        do {
            tools = try await child.discover()
        } catch let error as WrapperError {
            throw WrapperError("Server '\(server)' process '\(lane)' discovery failed: \(error.description)")
        } catch {
            throw WrapperError("Server '\(server)' process '\(lane)' could not initialize/discover tools; verify that it speaks MCP stdio and advertises tools.")
        }
        guard !stopping else { throw CancellationError() }
        logger.info("Discovered downstream tools", metadata: ["server": "\(server)", "process": "\(lane)", "count": "\(tools.count)"])
        return (child, tools)
    }

    private func call(server: String, parameters: CallTool.Parameters) async throws -> ToolCallResult {
        // A dedicated route stays pinned even when unhealthy; never fall back to the primary.
        guard !stopping, let child = dedicated[server]?[parameters.name] ?? children[server]?.first else {
            throw WrapperError("Downstream unavailable.")
        }
        return try await child.call(parameters, timeoutSeconds: Self.toolTimeoutSeconds(server: server, nativeTool: parameters.name))
    }

    func stop() async {
        stopping = true
        let children = self.children.values.flatMap { $0 }
        await withTaskGroup(of: Void.self) { group in
            for child in children { group.addTask { await child.stop() } }
        }
        self.children.removeAll()
        dedicated.removeAll()
    }
}
