import Foundation
import Logging
import MCP
import Testing
@testable import MCPHTTPWrapperCore

@Test(.timeLimit(.minutes(1)))
func startupAllowsSlowInitializationAndFinalDiscoveryPage() async throws {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    let configuration = Configuration(servers: ["alpha": ServerConfiguration(
        command: "python3", args: ["-B", "alpha_server.py"], env: ["FIXTURE_MODE": "slow-discovery"],
        cwd: root.appendingPathComponent("Fixtures", isDirectory: true))])
    let manager = DownstreamManager()
    do {
        let router = try await manager.start(configuration: configuration,
            logger: Logger(label: "test.discovery-timeout", factory: { _ in SwiftLogNoOpLogHandler() }))
        #expect(router.registry.tools.map(\.name) == ["__mcp_alpha_echo__", "alpha_Echo-Plain.v2", "alpha_environment"])
        await manager.stop()
    } catch {
        await manager.stop()
        throw error
    }
}

@Test func toolTimeoutPolicyMatchesOnlyExactNativeIdentity() {
    let servers = ["xcode", "Xcode", "XCODE", "xcode-alias", "alpha", ""]
    let tools = [
        "RunSomeTests", "runSomeTests", "RunSometests", "RUNSOMETESTS",
        "RunSomeTestsExtra", "RunSomeTests ", " RunSomeTests", "RunAllTests",
        "BuildProject", "RenderPreview", "__mcp_RunSomeTests__",
        "__mcp_xcode_RunSomeTests__", "xcode.RunSomeTests", "",
    ]
    for server in servers {
        for tool in tools {
            let expected: UInt64 = server == "xcode" && tool == "RunSomeTests" ? 180 : 60
            #expect(DownstreamManager.toolTimeoutSeconds(server: server, nativeTool: tool) == expected)
        }
    }
}

// Reuse the existing stdio fixture and lossless result generator. Only this
// test's child advertises RunSomeTests and delays its explicitly selected call.
private let timedXcodeFixture = #"""
import time
import fixture_common as fixture
original_tools = fixture.tools_for
original_result = fixture.result_for
def tools_for(server):
    tools = original_tools(server)
    tools[0]["name"] = "RunSomeTests"
    return tools
def result_for(server, name, arguments, meta=None):
    if name == "RunSomeTests" and arguments.get("options", {}).get("fixtureDelay"):
        time.sleep(61)
    return original_result(server, name, arguments, meta)
fixture.tools_for = tools_for
fixture.result_for = result_for
fixture.run("xcode")
"""#

@Test(.timeLimit(.minutes(3)))
func managerRunSomeTestsSurvivesSixtySecondsAndPreservesPayload() async throws {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    let configuration = Configuration(servers: ["xcode": ServerConfiguration(
        command: "python3", args: ["-B", "-c", timedXcodeFixture], env: [:],
        cwd: root.appendingPathComponent("Fixtures", isDirectory: true))])
    let manager = DownstreamManager()
    do {
        let router = try await manager.start(configuration: configuration,
            logger: Logger(label: "test.timeout-policy", factory: { _ in SwiftLogNoOpLogHandler() }))
        #expect(try router.registry.source(for: "xcode_RunSomeTests") == ToolSource(server: "xcode", nativeName: "RunSomeTests"))
        let operation = UUID().uuidString
        let arguments: [String: Value] = [
            "message": .string(operation),
            "options": ["fixtureDelay": true, "selectors": [.string("fixture/" + operation)]],
        ]
        let parameters = CallTool.Parameters(name: "xcode_RunSomeTests", arguments: arguments,
            meta: .init(additionalFields: ["operation": .string(operation), "literal": "data:;base64,SGVsbG8="]))
        let start = ContinuousClock.now
        let result = try await router.call(parameters)
        let elapsed = start.duration(to: .now)
        #expect(elapsed >= .seconds(61) && elapsed < .seconds(75))
        #expect(result.isError == false)
        // A successful result proves the manager passed the extended deadline
        // to the real Downstream, rather than merely defining an unused policy.
        let decoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result))
        let object = try #require(ToolPayloadEscaping.transform(decoded, protecting: false) as? [String: Any])
        let structured = try #require(object["structuredContent"] as? [String: Any])
        let received = try #require(structured["arguments"] as? [String: Any])
        #expect(structured["server"] as? String == "xcode")
        #expect(structured["nativeName"] as? String == "RunSomeTests")
        #expect(received as NSDictionary == ["message": operation, "options": [
            "fixtureDelay": true, "selectors": ["fixture/" + operation]]] as NSDictionary)
        let resultMeta = try #require(object["_meta"] as? [String: Any])
        let nested = try #require(resultMeta["nested"] as? [String: Any])
        #expect(nested["requestMeta"] as? NSDictionary == [
            "operation": operation, "literal": "data:;base64,SGVsbG8="] as NSDictionary)
        let subsequent = try await router.call(.init(name: "xcode_RunSomeTests", arguments: ["message": .string("after-" + operation)]))
        #expect(subsequent.isError == false)
        await manager.stop()
    } catch {
        await manager.stop()
        throw error
    }
}
