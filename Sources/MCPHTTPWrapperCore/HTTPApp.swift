// Adapted from the official Swift SDK's MCPConformance/Server/HTTPApp.swift.
// See THIRD_PARTY_NOTICES.md and LICENSES/swift-sdk.txt.
import Foundation
import Logging
import MCP
@preconcurrency import NIOCore
@preconcurrency import NIOPosix
@preconcurrency import NIOHTTP1

actor HTTPApp {
    private struct Session {
        let server: Server
        let transport: WrapperHTTPServerTransport
        var lastAccess: Date
    }
    private struct FixedID: SessionIDGenerator {
        let id: String
        func generateSessionID() -> String { id }
    }
    private let options: Options
    private let router: ToolRouter
    private let logger: Logger
    private let poolStatus: @Sendable () async -> [PoolStatus]
    private let statusFile: StatusFile?
    private var statusTask: Task<Void, Never>?
    private var statusPublished = false
    private var listener: Channel?
    private var connections: [ObjectIdentifier: Channel] = [:]
    private var sessions: [String: Session] = [:]
    private var stopping = false

    init(options: Options, router: ToolRouter, logger: Logger,
         poolStatus: @escaping @Sendable () async -> [PoolStatus] = { [] }) {
        self.options = options
        self.router = router
        self.logger = logger
        self.poolStatus = poolStatus
        self.statusFile = options.statusFile.map { StatusFile(path: $0) }
    }

    func run() async throws {
        guard !stopping else { return }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        do {
            let bootstrap = ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.backlog, value: 128)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer { channel in
                    channel.pipeline.configureHTTPServerPipeline(withPipeliningAssistance: false).flatMap {
                        channel.pipeline.addHandler(HTTPHandler(app: self))
                    }.flatMap {
                        channel.eventLoop.makeFutureWithTask { await self.track(channel) }
                    }
                }
                .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            let listener = try await bootstrap.bind(host: options.host, port: options.port).get()
            self.listener = listener
            if stopping { try? await listener.close() }
            else {
                logger.info("Listening on http://\(options.host):\(options.port)\(options.endpoint)")
                startStatusPublication()
            }
            let cleanup = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { break }
                    await expireSessions()
                }
            }
            try await listener.closeFuture.get()
            cleanup.cancel()
            await cleanup.value
            await stop()
            try await group.shutdownGracefully()
        } catch {
            await stop()
            try? await group.shutdownGracefully()
            throw WrapperError("Cannot serve HTTP on \(options.host):\(options.port); check that the address is available and the port is not in use.")
        }
    }

    private func startStatusPublication() {
        guard let statusFile else { return }
        statusTask = Task {
            var reportedFailure = false
            while !Task.isCancelled {
                let pools = await poolStatus()
                guard !stopping, !Task.isCancelled else { return }
                do {
                    try statusFile.publish(pools: pools)
                    statusPublished = true
                    reportedFailure = false
                } catch {
                    if !reportedFailure { logger.warning("Cannot publish wrapper status snapshot") }
                    reportedFailure = true
                }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
    }

    private func track(_ channel: Channel) async {
        guard !stopping else { try? await channel.close(); return }
        let id = ObjectIdentifier(channel)
        connections[id] = channel
        channel.closeFuture.whenComplete { _ in Task { await self.untrack(id) } }
    }
    private func untrack(_ id: ObjectIdentifier) { connections.removeValue(forKey: id) }

    func stop() async {
        stopping = true
        statusTask?.cancel()
        statusTask = nil
        if statusPublished {
            statusFile?.remove()
            statusPublished = false
        }
        try? await listener?.close()
        listener = nil
        let sessions = Array(sessions.values)
        self.sessions.removeAll()
        for session in sessions { await session.server.stop(); await session.transport.disconnect() }
        let channels = Array(connections.values)
        connections.removeAll()
        for channel in channels { try? await channel.close() }
    }

    private func expireSessions() async {
        let expired = sessions.filter { Date().timeIntervalSince($0.value.lastAccess) > 3600 }.map(\.key)
        for id in expired {
            if let session = sessions.removeValue(forKey: id) {
                await session.server.stop()
                await session.transport.disconnect()
            }
        }
    }

    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        guard !stopping else { return .error(statusCode: 503, .internalError("Server is shutting down")) }
        guard request.path == options.endpoint else { return .error(statusCode: 404, .invalidRequest("Unknown endpoint")) }
        // Validate before allocating a session, and also for unknown-session requests.
        let origin = OriginValidator.localhost(port: options.port)
        if let error = origin.validate(request, context: .init(httpMethod: request.method)) { return error }
        let id = request.header(HTTPHeaderName.sessionID)
        if let id, var session = sessions[id] {
            session.lastAccess = Date()
            sessions[id] = session
            let response = await session.transport.handleRequest(request)
            if request.method == "DELETE", response.statusCode == 200 {
                sessions.removeValue(forKey: id)
                await session.server.stop()
                await session.transport.disconnect()
            }
            return response
        }
        if id != nil { return .error(statusCode: 404, .invalidRequest("Session not found or expired; initialize a new session")) }
        guard request.method == "POST", let body = request.body,
              let message = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              message["method"] as? String == "initialize", message["id"] != nil else {
            return .error(statusCode: 400, .invalidRequest("Missing Mcp-Session-Id; send initialize first"))
        }
        let sessionID = UUID().uuidString
        let transport = WrapperHTTPServerTransport(
            sessionIDGenerator: FixedID(id: sessionID),
            validationPipeline: StandardValidationPipeline(validators: [
                origin, AcceptHeaderValidator(mode: .sseRequired), ContentTypeValidator(),
                ProtocolVersionValidator(), SessionValidator(),
            ]), retryInterval: 1000
        )
        let server = Server(name: "mcp-http-wrapper", version: "1.0.0", capabilities: .init(tools: .init()))
        await server.withMethodHandler(ListTools.self) { [router] params in
            guard params.cursor == nil else { throw MCPError.invalidParams("Wrapper tools/list has no additional pages") }
            return .init(tools: router.registry.tools)
        }
        await server.withMethodHandler(ProxyCallTool.self) { [router] parameters in try await router.call(parameters) }
        do {
            try await server.start(transport: ToolPayloadTransport(transport))
            guard !stopping else {
                await server.stop()
                await transport.disconnect()
                return .error(statusCode: 503, .internalError("Server is shutting down"))
            }
            sessions[sessionID] = Session(server: server, transport: transport, lastAccess: Date())
            let response = await transport.handleRequest(request)
            if case .error = response {
                sessions.removeValue(forKey: sessionID)
                await server.stop()
                await transport.disconnect()
            }
            return response
        } catch {
            await server.stop()
            await transport.disconnect()
            return .error(statusCode: 500, .internalError("Unable to initialize HTTP session"))
        }
    }
}

/// Mutable fields belong exclusively to the channel event loop. Async work captures only Sendable
/// request snapshots and Channel, never ChannelHandlerContext. At most one request is active.
private final class HTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    private let app: HTTPApp
    private var head: HTTPRequestHead?
    private var body = Data()
    private var rejected = false
    private var requestActive = false
    private var responseTask: Task<Void, Never>?

    init(app: HTTPApp) { self.app = app }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            // NIO's pipelining helper suppresses reads until response end, hiding
            // socket EOF during long-lived SSE. Keep reads enabled and explicitly
            // reject overlapping HTTP/1 requests on this connection instead.
            guard !requestActive else { context.close(promise: nil); return }
            requestActive = true
            self.head = head
            body = Data()
            rejected = false
            if let raw = head.headers.first(name: "content-length"),
               let length = Int(raw), length > Options.maximumBodyBytes { reject(context) }
        case .body(let buffer):
            guard !rejected else { return }
            guard buffer.readableBytes <= Options.maximumBodyBytes - body.count else { reject(context); return }
            body.append(contentsOf: buffer.readableBytesView)
        case .end:
            guard !rejected, let head else { return }
            self.head = nil
            var headers: [String: String] = [:]
            for (name, value) in head.headers {
                let key = name.lowercased()
                headers[key] = headers[key].map { $0 + ", " + value } ?? value
            }
            let request = HTTPRequest(method: head.method.rawValue, headers: headers,
                                      body: body.isEmpty ? nil : body,
                                      path: String(head.uri.split(separator: "?", maxSplits: 1).first ?? ""))
            body = Data()
            let channel = context.channel
            responseTask = Task { [app, weak self] in
                let response = await app.handle(request)
                do {
                    try await Self.write(response, channel: channel, version: head.version, keepAlive: head.isKeepAlive) { [weak self] in
                        self?.requestActive = false
                        self?.responseTask = nil
                    }
                }
                catch { try? await channel.close() }
            }
        }
    }

    private func reject(_ context: ChannelHandlerContext) {
        rejected = true
        body = Data()
        var head = HTTPResponseHead(version: .http1_1, status: .payloadTooLarge)
        head.headers.add(name: "content-length", value: "0")
        head.headers.add(name: "connection", value: "close")
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in channel.close(promise: nil) }
    }

    func channelInactive(context: ChannelHandlerContext) {
        responseTask?.cancel()
        responseTask = nil
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        responseTask?.cancel()
        context.close(promise: nil)
    }

    private static func write(_ response: HTTPResponse, channel: Channel, version: HTTPVersion, keepAlive: Bool, onEnd: @escaping @Sendable () -> Void) async throws {
        var head = HTTPResponseHead(version: version, status: .init(statusCode: response.statusCode))
        for (name, value) in response.headers { head.headers.add(name: name, value: value) }
        if !keepAlive { head.headers.replaceOrAdd(name: "connection", value: "close") }
        switch response {
        case .stream(let stream, _):
            head.headers.replaceOrAdd(name: "transfer-encoding", value: "chunked")
            try await channel.writeAndFlush(HTTPServerResponsePart.head(head)).get()
            for try await chunk in stream {
                try Task.checkCancellation()
                try await channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: chunk)))).get()
            }
        default:
            let data = response.bodyData ?? Data()
            head.headers.replaceOrAdd(name: "content-length", value: String(data.count))
            try await channel.writeAndFlush(HTTPServerResponsePart.head(head)).get()
            if !data.isEmpty {
                try await channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: data)))).get()
            }
        }
        try await channel.eventLoop.flatSubmit {
            onEnd()
            return channel.writeAndFlush(HTTPServerResponsePart.end(nil))
        }.get()
        if !keepAlive { try await channel.close() }
    }
}
