import Logging
import MCP

actor DownstreamManager {
    private var pools: [String: [String: WorkerPool]] = [:]
    private var dedicatedRoutes: [String: [String: String]] = [:]
    private var pendingChild: Downstream?
    private var shutdown: Task<Void, Never>?

    static func toolTimeoutSeconds(server: String, nativeTool: String) -> UInt64 {
        server == "xcode" && nativeTool == "RunSomeTests" ? 180 : 60
    }

    func start(configuration: Configuration, logger: Logger) async throws -> ToolRouter {
        var discovered: [(server: String, tools: [Tool])] = []
        do {
            for name in configuration.servers.keys.sorted() {
                let config = configuration.servers[name]!
                let (primary, tools) = try await startChild(server: name, lane: "primary", configuration: config, logger: logger)
                guard shutdown == nil else { throw CancellationError() }
                let general = WorkerPool(server: name, lane: "general", configuration: config,
                                         maxWorkers: config.maxProcesses - config.toolProcesses.count,
                                         primary: primary, tools: tools, logger: logger) {
                    try Downstream(name: name, lane: "elastic", configuration: config, logger: logger)
                }
                pools[name] = ["general": general]
                pendingChild = nil
                discovered.append((name, tools))
                await general.beginMonitoring()

                let catalog = Dictionary(grouping: tools, by: \.name)
                for (offset, group) in config.toolProcesses.enumerated() {
                    let lane = "dedicated-\(offset + 1)"
                    for native in group where catalog[native]?.count != 1 {
                        throw WrapperError("Server '\(name)': 'toolProcesses' requires exactly one primary descriptor for native tool '\(native)'.")
                    }
                    let (child, advertised) = try await startChild(server: name, lane: lane, configuration: config, logger: logger)
                    guard shutdown == nil else { throw CancellationError() }
                    let workerTools = Dictionary(grouping: advertised, by: \.name)
                    for native in group where workerTools[native] != catalog[native] {
                        throw WrapperError("Server '\(name)' process '\(lane)' must advertise the same descriptor for native tool '\(native)' as the primary process.")
                    }
                    let pool = WorkerPool(server: name, lane: lane, configuration: config, maxWorkers: 1,
                                          primary: child, tools: tools, logger: logger)
                    pools[name, default: [:]][lane] = pool
                    pendingChild = nil
                    for native in group { dedicatedRoutes[name, default: [:]][native] = lane }
                    await pool.beginMonitoring()
                }
            }
            guard shutdown == nil else { throw CancellationError() }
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
        guard shutdown == nil else { throw CancellationError() }
        let child: Downstream
        do {
            child = try Downstream(name: server, lane: lane, configuration: configuration, logger: logger)
        } catch let error as WrapperError {
            throw WrapperError("Server '\(server)' process '\(lane)' startup failed: \(error.description)")
        }
        pendingChild = child
        let tools: [Tool]
        do {
            tools = try await child.discover()
            guard await child.isHealthy() else { throw PoolError.unavailable }
        } catch let error as WrapperError {
            throw WrapperError("Server '\(server)' process '\(lane)' discovery failed: \(error.description)")
        } catch {
            throw WrapperError("Server '\(server)' process '\(lane)' could not initialize/discover tools; verify that it speaks MCP stdio and advertises tools.")
        }
        guard shutdown == nil else { throw CancellationError() }
        logger.info("Discovered downstream tools", metadata: ["server": "\(server)", "process": "\(lane)", "count": "\(tools.count)"])
        return (child, tools)
    }

    private func call(server: String, parameters: CallTool.Parameters) async throws -> ToolCallResult {
        guard shutdown == nil else { throw PoolError.stopped }
        let lane = dedicatedRoutes[server]?[parameters.name] ?? "general"
        guard let pool = pools[server]?[lane] else { throw PoolError.unavailable }
        return try await pool.call(parameters)
    }

    func snapshot() async -> [PoolStatus] {
        let ordered = pools.sorted { $0.key < $1.key }.flatMap { entry in
            entry.value.sorted { $0.key > $1.key }.map(\.value)
        }
        var result: [PoolStatus] = []
        for pool in ordered { result.append(await pool.snapshot()) }
        return result
    }

    func stop() async {
        if let shutdown { await shutdown.value; return }
        let pools = self.pools.values.flatMap { $0.values }
        let pending = pendingChild
        let shutdown = Task {
            await withTaskGroup(of: Void.self) { group in
                for pool in pools { group.addTask { await pool.stop() } }
                if let pending { group.addTask { await pending.stop() } }
            }
            self.pools.removeAll()
            self.dedicatedRoutes.removeAll()
            self.pendingChild = nil
        }
        self.shutdown = shutdown
        await shutdown.value
    }
}
