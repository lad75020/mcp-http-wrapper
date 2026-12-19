import MCP

public struct ToolSource: Sendable, Equatable, CustomStringConvertible {
    public let server: String
    public let nativeName: String
    public var description: String { "server '\(server)' tool '\(nativeName)'" }
}

/// Immutable after startup; all sessions share the same routing snapshot.
public struct ToolRegistry: Sendable {
    public let tools: [Tool]
    public let routes: [String: ToolSource]

    public static func exposedName(server: String, native: String) -> String {
        guard native.hasPrefix("__mcp_"), native.hasSuffix("__"), native.count > 8 else {
            return "\(server)_\(native)"
        }
        let inner = native.dropFirst(6).dropLast(2)
        return "__mcp_\(server)_\(inner)__"
    }

    public init(discovered: [(server: String, tools: [Tool])]) throws {
        var tools: [Tool] = []
        var routes: [String: ToolSource] = [:]
        for entry in discovered {
            for tool in entry.tools {
                let name = Self.exposedName(server: entry.server, native: tool.name)
                let source = ToolSource(server: entry.server, nativeName: tool.name)
                guard !entry.server.isEmpty, !tool.name.isEmpty,
                      name.utf8.count <= 128, name.utf8.allSatisfy({
                    (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
                        || [45, 46, 95].contains($0)
                }) else {
                    throw WrapperError("Invalid exposed tool name '\(name)' from \(source); both source names must be nonempty and the exposed name must fit within 128 ASCII letters, digits, underscores, hyphens or dots. Rename the tool or its server key.")
                }
                if let previous = routes[name] {
                    throw WrapperError("Duplicate exposed name '\(name)': \(previous) conflicts with \(source). Rename one native tool or server key.")
                }
                routes[name] = source
                tools.append(Tool(name: name, title: tool.title, description: tool.description,
                                  inputSchema: tool.inputSchema, annotations: tool.annotations,
                                  outputSchema: tool.outputSchema, icons: tool.icons, _meta: tool._meta))
            }
        }
        self.tools = tools
        self.routes = routes
    }

    public func source(for name: String) throws -> ToolSource {
        guard let source = routes[name] else {
            throw MCPError.invalidParams("Unknown exposed tool '\(name)'. Use tools/list to discover valid names.")
        }
        return source
    }
}

public enum ToolDiscovery {
    public static func allPages(
        fetch: @Sendable (String?) async throws -> (tools: [Tool], nextCursor: String?)
    ) async throws -> [Tool] {
        var cursor: String?
        var seen: Set<String> = []
        var tools: [Tool] = []
        repeat {
            let page = try await fetch(cursor)
            tools.append(contentsOf: page.tools)
            cursor = page.nextCursor
            if let cursor, !seen.insert(cursor).inserted {
                throw WrapperError("tools/list repeated a pagination cursor; downstream must return a new cursor or null.")
            }
        } while cursor != nil
        return tools
    }
}

public struct ToolRouter: Sendable {
    public typealias Caller = @Sendable (String, CallTool.Parameters) async throws -> ToolCallResult
    public let registry: ToolRegistry
    private let caller: Caller

    public init(registry: ToolRegistry, caller: @escaping Caller) {
        self.registry = registry
        self.caller = caller
    }

    public func call(_ parameters: CallTool.Parameters) async throws -> ToolCallResult {
        let source = try registry.source(for: parameters.name)
        do {
            return try await caller(source.server, .init(name: source.nativeName,
                                                        arguments: parameters.arguments, meta: parameters._meta))
        } catch {
            if Task.isCancelled { throw CancellationError() }
            // Downstream errors can contain arguments or results. Never copy their raw text.
            let message = (error as? PoolError).map { "\($0.message) Downstream \(source)." }
                ?? "Downstream server '\(source.server)' failed calling '\(source.nativeName)'; check that server's health and restart the wrapper if needed."
            return ToolCallResult([
                "content": [["type": "text", "text": .string(message)]],
                "isError": true,
            ])
        }
    }
}
