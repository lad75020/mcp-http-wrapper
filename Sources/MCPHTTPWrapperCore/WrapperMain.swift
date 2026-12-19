import Foundation
import Logging
import ServiceLifecycle
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

private actor Runtime {
    let manager = DownstreamManager()
    let options: Options
    let configuration: Configuration
    let logger: Logger
    var app: HTTPApp?
    var stopping = false

    init(options: Options, configuration: Configuration, logger: Logger) {
        self.options = options
        self.configuration = configuration
        self.logger = logger
    }

    func run() async throws {
        do {
            let router = try await manager.start(configuration: configuration, logger: logger)
            guard !stopping else { await manager.stop(); return }
            let app = HTTPApp(options: options, router: router, logger: logger) { [manager] in
                await manager.snapshot()
            }
            self.app = app
            try await app.run()
            await stop()
        } catch {
            let shutdownWasRequested = stopping
            await stop()
            if !shutdownWasRequested && !Task.isCancelled { throw error }
        }
    }

    func stop() async {
        stopping = true
        // Disconnect downstreams first to release any pending HTTP tool calls.
        await manager.stop()
        await app?.stop()
    }
}

private struct WrapperService: Service {
    let runtime: Runtime
    func run() async throws {
        try await withTaskCancellationOrGracefulShutdownHandler {
            try await runtime.run()
        } onCancelOrGracefulShutdown: {
            Task { await runtime.stop() }
        }
    }
}

public enum WrapperMain {
    public static func run() async {
        // A closed downstream pipe is a tool failure, never a wrapper-wide SIGPIPE crash.
        signal(SIGPIPE, SIG_IGN)
        do {
            let options = try Options.parse(Array(CommandLine.arguments.dropFirst()))
            if options.help { print(Options.usage); return }
            let expectedDigest = ProcessInfo.processInfo.environment[Configuration.expectedDigestEnvironmentKey]
            let configuration = try Configuration.load(path: options.config, expectedDigest: expectedDigest)
            let logger = Logger(label: "mcp-http-wrapper", factory: { StreamLogHandler.standardError(label: $0) })
            let runtime = Runtime(options: options, configuration: configuration, logger: logger)
            let group = ServiceGroup(services: [WrapperService(runtime: runtime)],
                                     gracefulShutdownSignals: [.sigint, .sigterm], logger: logger)
            try await group.run()
        } catch {
            let message = (error as? WrapperError)?.description ?? "Wrapper failed; check configuration and server availability."
            FileHandle.standardError.write(Data("mcp-http-wrapper: \(message)\n".utf8))
            exit(1)
        }
    }
}
