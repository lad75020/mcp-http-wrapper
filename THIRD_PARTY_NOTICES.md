The HTTP adapter in `Sources/MCPHTTPWrapperCore/HTTPApp.swift` is adapted from
`Sources/MCPConformance/Server/HTTPApp.swift` in the official
[modelcontextprotocol/swift-sdk](https://github.com/modelcontextprotocol/swift-sdk),
version 0.12.1, licensed under Apache License 2.0. It has been modified for bounded
request bodies, connection ownership, shutdown, and the wrapper's tool registry.
The SDK license is reproduced in `LICENSES/swift-sdk.txt`.

SwiftPM dependencies retain their respective licenses in their source checkouts.

`Sources/MCPHTTPWrapperCore/Vendored/StatefulHTTPServerTransport.swift` adapts
`Sources/MCP/Base/Transports/HTTPServer/StatefulHTTPServerTransport.swift` and the JSON-RPC classifier, SSE formatter, and content-type constants in
`HTTPServerTypes.swift` from the same SDK version under Apache 2.0.
Local changes add generation-guarded standalone SSE termination cleanup, including
resumed streams. Copyright remains with the swift-sdk contributors; the full
Apache 2.0 license is reproduced in `LICENSES/swift-sdk.txt`.
