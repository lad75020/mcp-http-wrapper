import Foundation

public struct Options: Sendable {
    public var config = "mcp-config.json"
    public var host = "127.0.0.1"
    public var port = 3000
    public var endpoint = "/mcp"
    public var statusFile: String?
    public var help = false
    public var allowRemote = false
    public static let maximumBodyBytes = 4 * 1024 * 1024

    public static let usage = """
    Usage: mcp-http-wrapper [options]
      --config <path>    JSON config (default: mcp-config.json)
      --host <address>   Loopback address (default: 127.0.0.1)
      --port <1-65535>   HTTP port (default: 3000)
      --endpoint <path>  MCP path (default: /mcp)
      --status-file <absolute-path>  Owner-private JSON snapshot at a path dedicated to this process
      --allow-remote    Acknowledge remote binding; currently rejected because authentication is not implemented
      --help            Show this help
    """

    public static func parse(_ arguments: [String]) throws -> Options {
        var result = Options()
        var index = 0
        while index < arguments.count {
            let flag = arguments[index]
            if flag == "--help" { result.help = true; index += 1; continue }
            if flag == "--allow-remote" { result.allowRemote = true; index += 1; continue }
            guard ["--config", "--host", "--port", "--endpoint", "--status-file"].contains(flag) else {
                throw WrapperError("Unknown argument '\(flag)'. Use --help for valid options.")
            }
            guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--"), !arguments[index + 1].isEmpty else {
                throw WrapperError("\(flag) requires a value. Use --help for an example.")
            }
            let value = arguments[index + 1]
            switch flag {
            case "--config": result.config = value
            case "--host": result.host = value
            case "--port":
                guard let port = Int(value), (1...65535).contains(port) else {
                    throw WrapperError("--port must be an integer between 1 and 65535.")
                }
                result.port = port
            case "--status-file":
                guard value.hasPrefix("/"), !value.contains("\0") else {
                    throw WrapperError("--status-file must be an absolute filesystem path.")
                }
                result.statusFile = value
            default: result.endpoint = value
            }
            index += 2
        }
        guard !result.endpoint.contains(where: { $0.isWhitespace || $0.isNewline }),
              result.endpoint.hasPrefix("/"), !result.endpoint.contains("?"),
              !result.endpoint.contains("#"), !result.endpoint.contains("\0") else {
            throw WrapperError("--endpoint must be an absolute HTTP path such as /mcp, without whitespace, query or fragment.")
        }
        if !["127.0.0.1", "localhost", "::1"].contains(result.host) {
            guard result.allowRemote else {
                throw WrapperError("Non-loopback binding requires --allow-remote and authentication. Use --host 127.0.0.1.")
            }
            throw WrapperError("Remote binding refused: authentication is not implemented. Use a loopback host and an authenticated reverse proxy.")
        }
        return result
    }
}
