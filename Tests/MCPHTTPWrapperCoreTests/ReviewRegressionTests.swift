import Foundation
import Logging
import MCP
import Testing
@testable import MCPHTTPWrapperCore

private actor WireTransport: Transport {
    nonisolated let logger = Logger(label: "test.wire", factory: { _ in SwiftLogNoOpLogHandler() })
    private let stream: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private(set) var sent: [Data] = []
    private var holdToolWrites = false
    private var toolWrite: CheckedContinuation<Void, Never>?
    private var writeStarted: CheckedContinuation<Void, Never>?

    func holdNextToolWrite() { holdToolWrites = true }
    func waitForToolWrite() async {
        if toolWrite != nil { return }
        await withCheckedContinuation { writeStarted = $0 }
    }
    func finishToolWrite() {
        holdToolWrites = false
        toolWrite?.resume()
        toolWrite = nil
    }

    init() { (stream, continuation) = AsyncThrowingStream.makeStream() }
    func connect() {}
    func disconnect() { continuation.finish() }
    func receive() -> AsyncThrowingStream<Data, Error> { stream }
    func push(_ data: Data) { continuation.yield(data) }
    func send(_ data: Data) async throws {
        sent.append(data)
        let message = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        if message["method"] as? String == "tools/call", holdToolWrites {
            await withCheckedContinuation { continuation in
                toolWrite = continuation
                writeStarted?.resume()
                writeStarted = nil
            }
        }
        if message["method"] as? String == "initialize" {
            let result: [String: Any] = ["protocolVersion": "2025-11-25", "capabilities": ["tools": [:]],
                                        "serverInfo": ["name": "test", "version": "1"]]
            continuation.yield(try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": message["id"]!, "result": result]))
        }
    }
}

/// Models a partial write whose completion depends on disconnect, even after
/// its task is cancelled. No later frame may enter this transport in that state.
private actor StalledFrameWire: Transport {
    nonisolated let logger = Logger(label: "test.stalled-wire", factory: { _ in SwiftLogNoOpLogHandler() })
    private let stream: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private var blocked: CheckedContinuation<Void, Error>?
    private(set) var sent: [Data] = []
    private(set) var disconnected = false

    init() { (stream, continuation) = AsyncThrowingStream.makeStream() }
    func connect() {}
    func receive() -> AsyncThrowingStream<Data, Error> { stream }
    func send(_ data: Data) async throws {
        sent.append(data)
        try await withCheckedThrowingContinuation { blocked = $0 }
    }
    func disconnect() {
        disconnected = true
        continuation.finish()
        blocked?.resume(throwing: CancellationError())
        blocked = nil
    }
}

@Test func unexpectedNormalEOFBecomesTerminalConnectionClosed() async throws {
    let wire = WireTransport()
    let transport = ToolPayloadTransport(wire)
    try await transport.connect()
    var iterator = await transport.receive().makeAsyncIterator()
    await wire.disconnect()
    await #expect(throws: MCPError.connectionClosed) { try await iterator.next() }
    // Explicit cleanup after a fatal EOF must also complete without self-await.
    await transport.disconnect()
}

@Test func intentionalPayloadTransportShutdownFinishesCleanly() async throws {
    let transport = ToolPayloadTransport(WireTransport())
    try await transport.connect()
    var iterator = await transport.receive().makeAsyncIterator()
    await transport.disconnect()
    #expect(try await iterator.next() == nil)
    await transport.disconnect()
}

@Test func cancelledFrameStillHasIndependentDeadlineAndFailsQueuedAndFutureSends() async throws {
    let wire = StalledFrameWire()
    let transport = OutboundFrameTransport(wire, frameTimeout: .milliseconds(100))
    try await transport.connect()
    let first = Data("partial frame".utf8)
    let active = Task { try await transport.send(first) }
    while await wire.sent.isEmpty { await Task.yield() }
    let queued = Task { try await transport.send(Data("next frame".utf8)) }
    active.cancel()
    let start = ContinuousClock.now
    await #expect(throws: WrapperError.self) { try await active.value }
    await #expect(throws: WrapperError.self) { try await queued.value }
    await #expect(throws: WrapperError.self) { try await transport.send(Data("later frame".utf8)) }
    #expect(start.duration(to: .now) < .seconds(2))
    // Join cleanup even if the resumed sender ran before the disconnect actor hop.
    while await !wire.disconnected { await Task.yield() }
    #expect(await wire.sent == [first])
    await transport.disconnect()
}

@Test func transportProtectsBatchToolResultsAndLeavesUnrelatedMessagesExact() async throws {
    let wire = WireTransport()
    let transport = ToolPayloadTransport(wire)
    try await transport.connect()
    let unrelated = Data(#"{"jsonrpc":"2.0","id":"init","method":"other","params":{"literal":"data:;base64,SGVsbG8="}}"#.utf8)
    try await transport.send(unrelated)
    #expect(await wire.sent.last == unrelated)
    await wire.push(unrelated)
    var iterator = await transport.receive().makeAsyncIterator()
    #expect(try await iterator.next() == unrelated)
    let request = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}"#.utf8)
    try await transport.send(request)
    // The string ID "1" is distinct from integer ID 1. Only the correlated tool
    // response is protected; unrelated envelopes and arbitrary keys remain exact.
    let batch = Data(#"[{"jsonrpc":"2.0","id":1,"result":{"tools":[{"description":"data:;base64,SGVsbG8=","data:;base64,SGVsbG8=":"__mcp_http_wrapper_string__:literal"}]}},{"jsonrpc":"2.0","id":"1","result":{"literal":"data:;base64,SGVsbG8="}}]"#.utf8)
    await wire.push(batch)
    let protected = try #require(try await iterator.next())
    // Force the same Value decoding/encoding conversions as AnyResponse and
    // TypedRequestHandler, then unwrap exactly one layer at the server boundary.
    let converted = try JSONEncoder().encode(JSONDecoder().decode(Value.self, from: protected))
    let objects = try JSONSerialization.jsonObject(with: converted) as! [[String: Any]]
    let tools = (objects[0]["result"] as! [String: Any])["tools"] as! [[String: Any]]
    #expect(tools[0]["description"] as? String == ToolPayloadEscaping.prefix + "data:;base64,SGVsbG8=")
    #expect(tools[0]["data:;base64,SGVsbG8="] as? String == ToolPayloadEscaping.prefix + "__mcp_http_wrapper_string__:literal")
    let originalObjects = try JSONSerialization.jsonObject(with: protected) as! [[String: Any]]
    #expect((originalObjects[1]["result"] as! [String: Any])["literal"] as? String == "data:;base64,SGVsbG8=")
    await transport.disconnect()
}

@Test func cancellationBeforeSDKRegistrationIsLatched() async throws {
    let wire = WireTransport()
    let transport = ToolPayloadTransport(wire)
    let client = Client(name: "test", version: "1")
    _ = try await client.connect(transport: transport)
    // Exercise the actual SDK send/task/continuation boundary, not a mock of it.
    for _ in 0..<50 {
        let request = ProxyCallTool.request(.init(name: "hung"))
        let relay = PendingCancellation(client: client, id: request.id)
        await transport.track(request.id, cancellation: relay)
        await relay.cancel()
        let context = try await client.send(request)
        await #expect(throws: CancellationError.self) {
            try await bounded(seconds: 2, cancel: { await client.disconnect() }) {
                try await context.value
            }
        }
        await relay.waitForSend()
        await transport.untrack(request.id)
    }
    let messages = try await wire.sent.map { try JSONSerialization.jsonObject(with: $0) as! [String: Any] }
    #expect(!messages.contains { $0["method"] as? String == "tools/call" })
    #expect(messages.filter { $0["method"] as? String == "notifications/cancelled" }.count == 50)
    // Race cancellation with the SDK's asynchronous pending registration too.
    for _ in 0..<50 {
        let request = ProxyCallTool.request(.init(name: "hung"))
        let relay = PendingCancellation(client: client, id: request.id)
        await transport.track(request.id, cancellation: relay)
        let context = try await client.send(request)
        await relay.cancel()
        await #expect(throws: CancellationError.self) {
            try await bounded(seconds: 2, cancel: { await client.disconnect() }) {
                try await context.value
            }
        }
        await relay.waitForSend()
        await transport.untrack(request.id)
    }
    await client.disconnect()
}

private actor SendProbe {
    private(set) var finished = false
    func finish() { finished = true }
}

@Test func sdkSendHookRunsAfterTheFrameWriterReturns() async throws {
    let wire = WireTransport()
    let transport = ToolPayloadTransport(OutboundFrameTransport(wire))
    let client = Client(name: "test", version: "1")
    _ = try await client.connect(transport: transport)
    await wire.holdNextToolWrite()
    let probe = SendProbe()
    let request = ProxyCallTool.request(.init(name: "held"))
    let relay = PendingCancellation(client: client, id: request.id, onSent: { await probe.finish() })
    await transport.track(request.id, cancellation: relay)
    let context = try await client.send(request)
    await wire.waitForToolWrite()
    #expect(await !probe.finished)
    await wire.finishToolWrite()
    await relay.waitForSend()
    #expect(await probe.finished)
    await relay.cancel()
    await #expect(throws: CancellationError.self) { try await context.value }
    await transport.untrack(request.id)
    await client.disconnect()
}

@Test func realDownstreamTimeoutAndExternalCancellationReleaseOwnership() async throws {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    let config = try Configuration.parse(Data(#"{"mcpServers":{"alpha":{"command":"python3","args":["-B","alpha_server.py"],"cwd":"Fixtures"}}}"#.utf8), relativeTo: root)
    let child = try Downstream(name: "alpha", configuration: #require(config.servers["alpha"]),
                               logger: Logger(label: "test.child", factory: { _ in SwiftLogNoOpLogHandler() }))
    do {
        _ = try await child.discover()
        let start = ContinuousClock.now
        await #expect(throws: (any Error).self) {
            try await child.call(.init(name: "__mcp_echo__", arguments: ["message": "__hang__"]), timeoutSeconds: 1)
        }
        #expect(start.duration(to: .now) < .seconds(3))
        _ = try await child.call(.init(name: "__mcp_echo__", arguments: ["message": "after-timeout"]))
        let pool = WorkerPool(server: "alpha", lane: "general", configuration: try #require(config.servers["alpha"]),
                              maxWorkers: 1, primary: child, tools: [], logger: Logger(label: "test.pool"))
        let active = Task { try await pool.call(.init(name: "__mcp_echo__", arguments: ["message": "__hang__"])) }
        try await Task.sleep(for: .milliseconds(100))
        let queued = (0..<20).map { _ in
            Task { try await pool.call(.init(name: "__mcp_echo__", arguments: ["message": "__hang__"])) }
        }
        try await Task.sleep(for: .milliseconds(50))
        for task in queued { task.cancel() }
        for task in queued {
            await #expect(throws: CancellationError.self) { try await task.value }
        }
        // Cancellation before queue registration must not leave an orphan ticket.
        for _ in 0..<50 {
            let immediate = Task { try await pool.call(.init(name: "__mcp_echo__", arguments: ["message": "__hang__"])) }
            immediate.cancel()
            await #expect(throws: CancellationError.self) { try await immediate.value }
        }
        active.cancel()
        await #expect(throws: CancellationError.self) { try await active.value }
        _ = try await pool.call(.init(name: "__mcp_echo__", arguments: ["message": "after-cancel"]))
        await pool.stop()
        await child.stop()
    } catch {
        await child.stop()
        throw error
    }
}
