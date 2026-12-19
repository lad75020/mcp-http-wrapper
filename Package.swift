// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "mcp-http-wrapper",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "MCPHTTPWrapperCore", targets: ["MCPHTTPWrapperCore"]),
        .executable(name: "mcp-http-wrapper", targets: ["mcp-http-wrapper"]),
        .executable(name: "mcp-wrapper-menu", targets: ["MCPWrapperMenu"]),
    ],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "0.12.1"),
        .package(url: "https://github.com/apple/swift-log.git", exact: "1.6.2"),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", exact: "2.6.0"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.94.0"),
        .package(url: "https://github.com/apple/swift-system.git", exact: "1.4.0"),
    ],
    targets: [
        .target(name: "MCPHTTPWrapperCore", dependencies: [
            .product(name: "MCP", package: "swift-sdk"),
            .product(name: "Logging", package: "swift-log"),
            .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
            .product(name: "SystemPackage", package: "swift-system"),
        ]),
        .executableTarget(name: "mcp-http-wrapper", dependencies: ["MCPHTTPWrapperCore"]),
        .executableTarget(name: "MCPWrapperMenu", dependencies: ["MCPHTTPWrapperCore"]),
        .testTarget(name: "MCPHTTPWrapperCoreTests", dependencies: ["MCPHTTPWrapperCore"]),
        .testTarget(name: "MCPWrapperMenuTests", dependencies: ["MCPWrapperMenu"]),
    ]
)
