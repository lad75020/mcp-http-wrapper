import Foundation
import Logging
import MCP

/// Results stay JSON objects so new content types and fields survive SDK upgrades.
public struct ToolCallResult: Codable, Hashable, Sendable {
    public var fields: [String: Value]
    public init(_ fields: [String: Value]) { self.fields = fields }
    public init(from decoder: Decoder) throws {
        fields = try decoder.singleValueContainer().decode([String: Value].self)
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(fields)
    }
    public var isError: Bool? { fields["isError"]?.boolValue }
}

public enum ProxyCallTool: MCP.Method {
    public static let name = "tools/call"
    public typealias Parameters = CallTool.Parameters
    public typealias Result = ToolCallResult
}

/// Internal strings remain escaped throughout ALL SDK type-erasure conversions.
/// Escape the prefix itself too, so an arbitrary literal prefix round-trips once.
/// Only tool payload values are touched; keys, IDs and unrelated methods are intact.
enum ToolPayloadEscaping {
    static let prefix = "__mcp_http_wrapper_string__:"

    static func transform(_ value: Any, protecting: Bool) -> Any {
        if let string = value as? String {
            if protecting {
                return string.hasPrefix("data:") || string.hasPrefix(prefix) ? prefix + string : string
            }
            return string.hasPrefix(prefix) ? String(string.dropFirst(prefix.count)) : string
        }
        if let object = value as? [String: Any] { return object.mapValues { transform($0, protecting: protecting) } }
        if let array = value as? [Any] { return array.map { transform($0, protecting: protecting) } }
        return value
    }
}

/// Client.send returns before installing its continuation. This relay is notified
/// by Transport.send, which the SDK invokes AFTER installing it. Cancellation is
/// latched before registration and delivered at that boundary, never lost.
actor PendingCancellation {
    private let client: Client
    private let id: ID
    private var registered = false
    private var cancelled = false

    init(client: Client, id: ID) { self.client = client; self.id = id }

    func didRegister() async -> Bool {
        registered = true
        if cancelled { try? await client.cancelRequest(id, reason: "Wrapper request cancelled") }
        return !cancelled
    }

    func cancel() async {
        guard !cancelled else { return }
        cancelled = true
        if registered { try? await client.cancelRequest(id, reason: "Wrapper request cancelled") }
    }
}

/// Protect inbound tool payloads before SDK Value decoding, and unwrap outbound
/// payloads after the final SDK encoding. Works for stdio batch envelopes too.
actor ToolPayloadTransport: Transport, HTTPContextProviding {
    nonisolated let logger = Logger(label: "wrapper.tool-payload", factory: { _ in SwiftLogNoOpLogHandler() })
    private let base: any Transport
    private var incomingResponses: Set<ID> = []
    private var outgoingResponses: Set<ID> = []
    private var cancellations: [ID: PendingCancellation] = [:]
    private var reader: Task<Void, Never>?
    private let stream: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation

    init(_ base: any Transport) {
        self.base = base
        (stream, continuation) = AsyncThrowingStream.makeStream()
    }

    func track(_ id: ID, cancellation: PendingCancellation) { cancellations[id] = cancellation }
    func untrack(_ id: ID) {
        cancellations.removeValue(forKey: id)
        incomingResponses.remove(id)
    }

    func connect() async throws {
        try await base.connect()
        reader = Task {
            defer { reader = nil }
            do {
                for try await data in await base.receive() {
                    continuation.yield(try rewrite(data, protecting: true))
                }
                // SDK 0.12.1 retries normal EOF forever. Only our intentional
                // disconnect cancels this reader; all other EOF is terminal.
                continuation.finish(throwing: Task.isCancelled ? nil : MCPError.connectionClosed)
            } catch { continuation.finish(throwing: error) }
        }
    }
    func disconnect() async {
        reader?.cancel()
        reader = nil
        continuation.finish()
        await base.disconnect()
    }
    func receive() -> AsyncThrowingStream<Data, Error> { stream }
    func httpRequestContext(for id: ID) async -> HTTPRequest? {
        await (base as? any HTTPContextProviding)?.httpRequestContext(for: id)
    }

    func send(_ data: Data) async throws {
        // Decode only envelope IDs here; arbitrary payload strings never use SDK Value.
        let envelopes = try JSONSerialization.jsonObject(with: data)
        let messages = (envelopes as? [[String: Any]]) ?? ((envelopes as? [String: Any]).map { [$0] } ?? [])
        for message in messages {
            if message["method"] != nil, let id = Self.id(message), let relay = cancellations[id] {
                guard await relay.didRegister() else { throw CancellationError() }
            }
        }
        try await base.send(rewrite(data, protecting: false))
    }

    private static func id(_ message: [String: Any]) -> ID? {
        guard let value = message["id"], let data = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed) else { return nil }
        return try? JSONDecoder().decode(ID.self, from: data)
    }

    private func rewrite(_ data: Data, protecting: Bool) throws -> Data {
        let json = try JSONSerialization.jsonObject(with: data)
        var changed = false
        func envelope(_ value: Any) -> Any {
            guard var message = value as? [String: Any], let id = Self.id(message) else { return value }
            if let method = message["method"] as? String {
                guard method == "tools/call" || method == "tools/list" else { return value }
                if protecting { outgoingResponses.insert(id) } else { incomingResponses.insert(id) }
                if method == "tools/call", let params = message["params"] {
                    message["params"] = ToolPayloadEscaping.transform(params, protecting: protecting)
                    changed = true
                }
            } else {
                let matches = protecting ? incomingResponses.remove(id) != nil : outgoingResponses.remove(id) != nil
                if matches, let result = message["result"] {
                    message["result"] = ToolPayloadEscaping.transform(result, protecting: protecting)
                    changed = true
                }
            }
            return message
        }
        let rewritten: Any
        if let batch = json as? [Any] { rewritten = batch.map(envelope) }
        else { rewritten = envelope(json) }
        return changed ? try JSONSerialization.data(withJSONObject: rewritten, options: [.sortedKeys, .fragmentsAllowed]) : data
    }
}
