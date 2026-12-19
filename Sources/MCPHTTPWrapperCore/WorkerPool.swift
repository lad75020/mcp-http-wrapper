import Foundation
import Logging
import MCP

enum PoolError: String, Error {
    case overloaded, expired, unavailable, stopped

    var message: String {
        switch self {
        case .overloaded: "[mcp-http-wrapper:queue_overloaded] The tool queue is full."
        case .expired: "[mcp-http-wrapper:queue_expired] The tool waited too long to send."
        case .unavailable: "[mcp-http-wrapper:pool_unavailable] The tool pool has no healthy worker."
        case .stopped: "[mcp-http-wrapper:pool_stopped] The tool pool is stopping."
        }
    }
}

protocol PoolWorker: Sendable {
    func discover() async throws -> [Tool]
    func isHealthy() async -> Bool
    func call(_ parameters: CallTool.Parameters, timeoutSeconds: UInt64,
              sendBy: ContinuousClock.Instant?, onSent: @escaping @Sendable () async -> Void) async throws -> ToolCallResult
    func stop() async
}

struct PoolStatus: Codable, Sendable {
    let server: String
    let lane: String
    let workers: Int
    let maxWorkers: Int
    let active: Int
    let starting: Int
    let queued: Int
    let queueLimit: Int
    let oldestWaitMilliseconds: Int
    let lastWaitMilliseconds: Int?
    let rejected: Int
    let expired: Int
}

actor WorkerPool {
    typealias Factory = @Sendable () throws -> any PoolWorker
    private typealias Reply = CheckedContinuation<ToolCallResult, Error>

    private struct Ticket {
        let id: UUID
        let parameters: CallTool.Parameters
        let entered: ContinuousClock.Instant
        let deadline: ContinuousClock.Instant
        let reply: Reply
        let queueDepth: Int
        let queuedBehind: String?
        var timer: Task<Void, Never>?
    }

    private struct Active {
        let worker: Int
        let tool: String
        let task: Task<Void, Never>
        var reply: Reply?
    }

    private let server: String
    private let lane: String
    private let maxWorkers: Int
    private let configuration: ServerConfiguration
    private let catalog: [String: [Tool]]
    private let factory: Factory?
    private let logger: Logger
    private let traceLatency: Bool
    private var workers: [Int: any PoolWorker]
    private var retiring: Set<Int> = []
    private var nextWorker = 1
    private var queue: [Ticket] = []
    private var active: [UUID: Active] = [:]
    private var handoff: UUID?
    private var startup: Task<Void, Never>?
    private var startingWorker: (any PoolWorker)?
    private var scaleTimer: Task<Void, Never>?
    private var backlogSince: ContinuousClock.Instant?
    private var attemptedForBacklog = false
    private var scaleDisabled = false
    private var monitor: Task<Void, Never>?
    private var shutdown: Task<Void, Never>?
    private var lastWait: Int?
    private var rejected = 0
    private var expired = 0

    init(server: String, lane: String, configuration: ServerConfiguration, maxWorkers: Int,
         primary: any PoolWorker, tools: [Tool], logger: Logger, factory: Factory? = nil) {
        self.server = server
        self.lane = lane
        self.maxWorkers = maxWorkers
        self.configuration = configuration
        self.catalog = Dictionary(grouping: tools, by: \.name)
        self.factory = factory
        self.logger = logger
        self.traceLatency = ProcessInfo.processInfo.environment["MCP_WRAPPER_TRACE_LATENCY"] == "1"
        self.workers = [0: primary]
    }

    func beginMonitoring() {
        guard monitor == nil, shutdown == nil else { return }
        monitor = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                for (id, worker) in workers where !retiring.contains(id) {
                    if !(await worker.isHealthy()) { retire(id) }
                }
            }
        }
    }

    func call(_ parameters: CallTool.Parameters) async throws -> ToolCallResult {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (reply: Reply) in
                guard !Task.isCancelled else { reply.resume(throwing: CancellationError()); return }
                guard shutdown == nil else { reply.resume(throwing: PoolError.stopped); return }
                pump()
                guard workers.count > retiring.count else { reply.resume(throwing: PoolError.unavailable); return }
                let immediate = queue.isEmpty && handoff == nil && idleWorker() != nil
                guard immediate || queue.count < configuration.queueLimit else {
                    rejected += 1
                    reply.resume(throwing: PoolError.overloaded)
                    return
                }
                let now = ContinuousClock.now
                let deadline = now + .seconds(configuration.queueWaitSeconds)
                var ticket = Ticket(id: id, parameters: parameters, entered: now, deadline: deadline,
                                    reply: reply, queueDepth: queue.count,
                                    queuedBehind: queue.last?.parameters.name ?? active.values.first?.tool)
                if !immediate {
                    ticket.timer = Task {
                        do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                        expireHead()
                        pump()
                    }
                }
                queue.append(ticket)
                pump()
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        if let index = queue.firstIndex(where: { $0.id == id }) {
            let ticket = queue.remove(at: index)
            ticket.timer?.cancel()
            ticket.reply.resume(throwing: CancellationError())
            pump()
        } else if let call = active[id] {
            call.task.cancel()
            active[id]?.reply = nil
            call.reply?.resume(throwing: CancellationError())
        }
    }

    private func expireHead() {
        while let first = queue.first, first.deadline <= .now {
            queue.removeFirst()
            first.timer?.cancel()
            expired += 1
            first.reply.resume(throwing: PoolError.expired)
        }
    }

    private func idleWorker() -> Int? {
        let occupied = Set(active.values.map(\.worker))
        return workers.keys.sorted().first { !occupied.contains($0) && !retiring.contains($0) }
    }

    private func pump() {
        guard shutdown == nil else { return }
        expireHead()
        if handoff == nil, let id = idleWorker(), let worker = workers[id], !queue.isEmpty {
            let ticket = queue.removeFirst()
            ticket.timer?.cancel()
            handoff = ticket.id
            let timeout = DownstreamManager.toolTimeoutSeconds(server: server, nativeTool: ticket.parameters.name)
            let dispatched = ContinuousClock.now
            let task = Task {
                let result: Result<ToolCallResult, Error>
                do {
                    try Task.checkCancellation()
                    result = try await .success(worker.call(ticket.parameters, timeoutSeconds: timeout,
                        sendBy: ticket.deadline, onSent: { await self.sent(ticket.id, entered: ticket.entered) }))
                } catch {
                    result = .failure(error)
                }
                if traceLatency {
                    let outcome: String
                    switch result {
                    case .success: outcome = "response"
                    case .failure: outcome = Task.isCancelled ? "cancelled" : "failed"
                    }
                    logger.info("Call latency", metadata: [
                        "server": "\(server)", "process": "\(lane)", "tool": "\(ticket.parameters.name)",
                        "queued_behind": "\(ticket.queuedBehind ?? "none")", "queue_depth": "\(ticket.queueDepth)",
                        "queue_ms": "\(milliseconds(ticket.entered.duration(to: dispatched)))",
                        "downstream_ms": "\(milliseconds(dispatched.duration(to: .now)))", "outcome": "\(outcome)",
                    ])
                }
                if !(await worker.isHealthy()) { retire(id) }
                complete(ticket.id, result: result)
            }
            active[ticket.id] = Active(worker: id, tool: ticket.parameters.name, task: task, reply: ticket.reply)
        }
        updateScaling()
    }

    private func sent(_ id: UUID, entered: ContinuousClock.Instant) {
        guard handoff == id else { return }
        lastWait = milliseconds(entered.duration(to: .now))
        handoff = nil
        pump()
    }

    private func complete(_ id: UUID, result: Result<ToolCallResult, Error>) {
        let call = active.removeValue(forKey: id)
        if case .failure(let error) = result, (error as? PoolError) == .expired { expired += 1 }
        // Covers failures before SDK send, when the transport hook cannot run.
        if handoff == id { handoff = nil }
        call?.reply?.resume(with: result)
        pump()
    }

    private func retire(_ id: Int) {
        guard shutdown == nil, let worker = workers[id], retiring.insert(id).inserted else { return }
        if workers.count == retiring.count {
            for ticket in queue {
                ticket.timer?.cancel()
                ticket.reply.resume(throwing: PoolError.unavailable)
            }
            queue.removeAll()
        }
        pump()
        // Keep fixed children failed-closed until shutdown. A lost transport
        // does not prove a stateful primary/dedicated tool has stopped working.
        // A running elastic process, in contrast, must be reaped before its
        // slot can be used again.
        guard id != 0 else { return }
        Task {
            // Keep the process slot reserved until the child is reaped.
            await worker.stop()
            workers.removeValue(forKey: id)
            retiring.remove(id)
            pump()
        }
    }

    private func updateScaling() {
        guard !queue.isEmpty else {
            backlogSince = nil
            attemptedForBacklog = false
            scaleTimer?.cancel()
            scaleTimer = nil
            return
        }
        let since = backlogSince ?? .now
        backlogSince = since
        guard let factory, !scaleDisabled, !attemptedForBacklog, startup == nil,
              workers[0] != nil, !retiring.contains(0), workers.count < maxWorkers,
              idleWorker() == nil, scaleTimer == nil else { return }
        let deadline = since + .milliseconds(configuration.scaleUpDelayMilliseconds)
        scaleTimer = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            scaleTimer = nil
            expireHead()
            guard shutdown == nil, !queue.isEmpty, workers[0] != nil, !retiring.contains(0),
                  workers.count < maxWorkers, idleWorker() == nil else { pump(); return }
            startWorker(factory)
        }
    }

    private func startWorker(_ factory: Factory) {
        do {
            let worker = try factory()
            startingWorker = worker
            startup = Task {
                do {
                    let tools = try await worker.discover()
                    guard Dictionary(grouping: tools, by: \.name) == catalog else {
                        scaleDisabled = true
                        throw WrapperError("Elastic worker catalog differs from primary catalog.")
                    }
                    guard await worker.isHealthy(), shutdown == nil,
                          workers[0] != nil, !retiring.contains(0) else { throw PoolError.unavailable }
                    workers[nextWorker] = worker
                    nextWorker += 1
                } catch {
                    attemptedForBacklog = !queue.isEmpty
                    if shutdown == nil { logStartupFailure() }
                    await worker.stop()
                }
                startingWorker = nil
                startup = nil
                pump()
            }
        } catch {
            attemptedForBacklog = true
            logStartupFailure()
        }
    }

    private func logStartupFailure() {
        logger.warning("Elastic worker failed startup or catalog validation",
                       metadata: ["server": "\(server)", "lane": "\(lane)"])
    }

    func snapshot() -> PoolStatus {
        PoolStatus(server: server, lane: lane, workers: workers.count - retiring.count,
                   maxWorkers: maxWorkers, active: active.count, starting: startup == nil ? 0 : 1,
                   queued: queue.count, queueLimit: configuration.queueLimit,
                   oldestWaitMilliseconds: queue.first.map { milliseconds($0.entered.duration(to: .now)) } ?? 0,
                   lastWaitMilliseconds: lastWait, rejected: rejected, expired: expired)
    }

    private func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000)
    }

    func stop() async {
        if let shutdown { await shutdown.value; return }
        monitor?.cancel()
        scaleTimer?.cancel()
        let startup = self.startup
        startup?.cancel()
        let children = Array(workers.values) + (startingWorker.map { [$0] } ?? [])
        let calls = active.values.map(\.task)
        for ticket in queue {
            ticket.timer?.cancel()
            ticket.reply.resume(throwing: PoolError.stopped)
        }
        queue.removeAll()
        for id in Array(active.keys) {
            active[id]?.reply?.resume(throwing: PoolError.stopped)
            active[id]?.reply = nil
            active[id]?.task.cancel()
        }
        let shutdown = Task {
            await withTaskGroup(of: Void.self) { group in
                for child in children { group.addTask { await child.stop() } }
            }
            await startup?.value
            for call in calls { await call.value }
            workers.removeAll()
            retiring.removeAll()
        }
        self.shutdown = shutdown
        await shutdown.value
    }
}
