import Foundation
import Logging
import MCP
import Testing
@testable import MCPHTTPWrapperCore

private let logger = Logger(label: "test.pool", factory: { _ in SwiftLogNoOpLogHandler() })
private let descriptor = Tool(name: "fixture", description: "fixture", inputSchema: ["type": "object"])
private let answer = ToolCallResult(["isError": false])

private actor PoolFixture: PoolWorker {
    let tools: [Tool]
    private var healthy = true
    private var pending: [String: CheckedContinuation<ToolCallResult, Error>] = [:]
    private var sendGate: CheckedContinuation<Void, Never>?
    private var discoveryGate: CheckedContinuation<Void, Never>?
    private let heldSend: String?
    private let holdDiscovery: Bool
    private(set) var received: [String] = []
    private(set) var discoveries = 0
    private(set) var stopped = false

    init(tools: [Tool] = [descriptor], heldSend: String? = nil, holdDiscovery: Bool = false) {
        self.tools = tools
        self.heldSend = heldSend
        self.holdDiscovery = holdDiscovery
    }

    func discover() async throws -> [Tool] {
        discoveries += 1
        if holdDiscovery, !stopped { await withCheckedContinuation { discoveryGate = $0 } }
        if stopped { throw CancellationError() }
        return tools
    }

    func isHealthy() -> Bool { healthy }

    func call(_ parameters: CallTool.Parameters, timeoutSeconds: UInt64,
              sendBy: ContinuousClock.Instant?, onSent: @escaping @Sendable () async -> Void) async throws -> ToolCallResult {
        let label = parameters.name
        received.append(label)
        if label == heldSend { await withCheckedContinuation { sendGate = $0 } }
        await onSent()
        return try await withCheckedThrowingContinuation { continuation in
            if !healthy { continuation.resume(throwing: PoolError.unavailable) }
            else { pending[label] = continuation }
        }
    }

    func canReply(_ label: String) -> Bool { pending[label] != nil }
    func reply(_ label: String) { pending.removeValue(forKey: label)?.resume(returning: answer) }
    func finishSend() {
        sendGate?.resume()
        sendGate = nil
    }
    func stop() {
        guard !stopped else { return }
        stopped = true
        healthy = false
        finishSend()
        discoveryGate?.resume()
        discoveryGate = nil
        for continuation in pending.values { continuation.resume(throwing: PoolError.unavailable) }
        pending.removeAll()
    }
}

private func eventually(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    while !(await condition()) {
        guard ContinuousClock.now < deadline else { throw WrapperError("Fixture state did not arrive") }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private func makePool(primary: PoolFixture, extra: PoolFixture? = nil, limit: Int = 64,
                      delay: Int = 30) -> WorkerPool {
    let factory: WorkerPool.Factory?
    if let extra { factory = { extra } } else { factory = nil }
    return WorkerPool(server: "fixture", lane: "general",
                      configuration: .init(command: "fixture", args: [], env: [:], cwd: nil,
                                           queueLimit: limit, queueWaitSeconds: 1, scaleUpDelayMilliseconds: delay),
                      maxWorkers: extra == nil ? 1 : 2, primary: primary, tools: [descriptor],
                      logger: logger, factory: factory)
}

@Test func poolScalesLazilyAndHoldsHandoffUntilFrameFinishes() async throws {
    let primary = PoolFixture(heldSend: "first")
    let extra = PoolFixture()
    let pool = makePool(primary: primary, extra: extra, delay: 150)
    do {
        let first = Task { try await pool.call(.init(name: "first")) }
        try await eventually { await primary.received == ["first"] }
        #expect(await extra.discoveries == 0)
        let second = Task { try await pool.call(.init(name: "second")) }
        try await eventually { await pool.snapshot().queued == 1 }
        #expect(await pool.snapshot().starting == 0)
        let third = Task { try await pool.call(.init(name: "third")) }
        try await eventually { await pool.snapshot().queued == 2 }
        try await eventually { await pool.snapshot().workers == 2 }
        #expect(await extra.received.isEmpty)
        await primary.finishSend()
        try await eventually { await extra.canReply("second") }
        #expect(await pool.snapshot().queued == 1)
        #expect(await pool.snapshot().maxWorkers == 2)
        await extra.reply("second")
        #expect(try await second.value == answer)
        try await eventually { await extra.canReply("third") }
        await extra.reply("third")
        #expect(try await third.value == answer)
        #expect(await extra.received == ["second", "third"])
        #expect(await extra.discoveries == 1)
        try await eventually { await primary.canReply("first") }
        await primary.reply("first")
        #expect(try await first.value == answer)
        await pool.stop()
    } catch {
        await pool.stop()
        throw error
    }
}

@Test func poolQueueCapacityDeadlineAndCancellation() async throws {
    let primary = PoolFixture()
    let pool = makePool(primary: primary, limit: 1)
    do {
        let active = Task { try await pool.call(.init(name: "active")) }
        try await eventually { await primary.canReply("active") }
        let cancelled = Task { try await pool.call(.init(name: "cancelled")) }
        try await eventually { await pool.snapshot().queued == 1 }
        await #expect(throws: PoolError.overloaded) { try await pool.call(.init(name: "overload")) }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let expired = Task { try await pool.call(.init(name: "expired")) }
        try await eventually { await pool.snapshot().queued == 1 }
        await #expect(throws: PoolError.expired) { try await expired.value }
        active.cancel()
        await #expect(throws: CancellationError.self) { try await active.value }
        #expect(await primary.received == ["active"])
        let status = await pool.snapshot()
        #expect(status.rejected == 1 && status.expired == 1 && status.queued == 0)
        await pool.stop()
    } catch {
        await pool.stop()
        throw error
    }
}

@Test func deadPrimaryIsNotReplacedAndInFlightCallIsNotReplayed() async throws {
    let primary = PoolFixture()
    let extra = PoolFixture()
    let pool = makePool(primary: primary, extra: extra, limit: 0)
    do {
        let dying = Task { try await pool.call(.init(name: "once")) }
        try await eventually { await primary.canReply("once") }
        await #expect(throws: PoolError.overloaded) { try await pool.call(.init(name: "busy")) }
        await primary.stop()
        await #expect(throws: PoolError.unavailable) { try await dying.value }
        await #expect(throws: PoolError.unavailable) { try await pool.call(.init(name: "next")) }
        #expect(await extra.discoveries == 0)
        #expect(await primary.received == ["once"])
        await pool.stop()
    } catch {
        await pool.stop()
        throw error
    }
}

@Test func mismatchedWorkerIsReapedBeforeItCanReceiveCalls() async throws {
    let primary = PoolFixture()
    let extra = PoolFixture(tools: [descriptor, Tool(name: "unexpected", description: nil, inputSchema: ["type": "object"])])
    let pool = makePool(primary: primary, extra: extra)
    do {
        let active = Task { try await pool.call(.init(name: "active")) }
        try await eventually { await primary.canReply("active") }
        let waiting = Task { try await pool.call(.init(name: "waiting")) }
        try await eventually { await extra.stopped }
        #expect(await extra.received.isEmpty)
        #expect(await pool.snapshot().workers == 1)
        await primary.reply("active")
        _ = try await active.value
        try await eventually { await primary.canReply("waiting") }
        await primary.reply("waiting")
        _ = try await waiting.value
        await pool.stop()
    } catch {
        await pool.stop()
        throw error
    }
}

@Test func poolStopReapsStartupAndSettlesQueuedAndActiveCalls() async throws {
    let primary = PoolFixture()
    let extra = PoolFixture(holdDiscovery: true)
    let pool = makePool(primary: primary, extra: extra)
    do {
        let running = Task { try await pool.call(.init(name: "running")) }
        try await eventually { await primary.canReply("running") }
        let waiting = Task { try await pool.call(.init(name: "waiting")) }
        try await eventually { await extra.discoveries == 1 }
        #expect(await pool.snapshot().starting == 1)
        await pool.stop()
        await #expect(throws: PoolError.stopped) { try await running.value }
        await #expect(throws: PoolError.stopped) { try await waiting.value }
        #expect(await extra.stopped)
        #expect(await primary.stopped)
        #expect(await pool.snapshot().workers == 0)
    } catch {
        await pool.stop()
        throw error
    }
}

@Test func statusSnapshotIsPrivateAndRemoved() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = StatusFile(path: directory.appendingPathComponent("status.json").path)
    let pool = makePool(primary: PoolFixture())
    try file.publish(pools: [await pool.snapshot()])
    let data = try Data(contentsOf: URL(fileURLWithPath: file.path))
    let snapshot = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(snapshot["ready"] as? Bool == true)
    #expect(snapshot["pid"] as? Int32 == ProcessInfo.processInfo.processIdentifier)
    let pools = try #require(snapshot["pools"] as? [[String: Any]])
    #expect(pools.first?["lane"] as? String == "general")
    #expect(pools.first?["workers"] as? Int == 1)
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    #expect(attributes[.posixPermissions] as? Int == 0o600)
    file.remove()
    #expect(!FileManager.default.fileExists(atPath: file.path))
    await pool.stop()
}

@Test func dedicatedLaneKeepsItsOwnCapacityAndNeverFallsBack() async throws {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    let configuration = Configuration(servers: ["alpha": ServerConfiguration(
        command: "python3", args: ["-B", "alpha_server.py"], env: [:],
        cwd: root.appendingPathComponent("Fixtures", isDirectory: true),
        toolProcesses: [["__mcp_echo__"]], maxProcesses: 3, queueLimit: 0)])
    let manager = DownstreamManager()
    do {
        let router = try await manager.start(configuration: configuration, logger: logger)
        let initial = await manager.snapshot()
        #expect(initial.map(\.lane) == ["general", "dedicated-1"])
        #expect(initial.map(\.maxWorkers) == [2, 1])
        #expect(initial.map(\.workers) == [1, 1])
        let dedicated = Task {
            try await router.call(.init(name: "__mcp_alpha_echo__", arguments: ["message": "__hang__"]))
        }
        try await eventually { await manager.snapshot().last?.active == 1 }
        let rejected = try await router.call(.init(name: "__mcp_alpha_echo__"))
        #expect(rejected.isError == true)
        let encoded = String(decoding: try JSONEncoder().encode(rejected), as: UTF8.self)
        #expect(encoded.contains("mcp-http-wrapper:queue_overloaded"))
        let general = try await router.call(.init(name: "alpha_Echo-Plain.v2"))
        #expect(general.isError == false)
        dedicated.cancel()
        await #expect(throws: CancellationError.self) { try await dedicated.value }
        await manager.stop()
    } catch {
        await manager.stop()
        throw error
    }
}
