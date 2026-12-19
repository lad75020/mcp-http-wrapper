import Foundation
import MCP
import Testing
@testable import MCPHTTPWrapperCore

private let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
private func parse(_ json: String) throws -> Configuration {
    try Configuration.parse(Data(json.utf8), relativeTo: directory)
}

@Test func configurationDefaultsAndRelativeDirectory() throws {
    let config = try parse(#"{"mcpServers":{"alpha":{"command":"python3","cwd":"Fixtures"}}}"#)
    let server = try #require(config.servers["alpha"])
    #expect(server.command == "python3")
    #expect(server.args == [])
    #expect(server.env == [:])
    #expect(server.toolProcesses == [])
    #expect(server.maxProcesses == 1 && server.queueLimit == 64)
    #expect(server.queueWaitSeconds == 30 && server.scaleUpDelayMilliseconds == 250)
    #expect(server.cwd?.path == directory.appendingPathComponent("Fixtures").path)
    let configured = try parse(#"{"mcpServers":{"beta":{"command":"/bin/test","args":["a b","$HOME"],"env":{"VALUE":"42"}}}}"#)
    #expect(configured.servers["beta"]?.args == ["a b", "$HOME"])
    #expect(configured.servers["beta"]?.env == ["VALUE": "42"])
}

@Test func acceptsDedicatedToolProcesses() throws {
    let config = try parse(#"{"mcpServers":{"alpha":{"command":"python3","toolProcesses":[["Echo-Plain.v2"],["__mcp_echo__","environment"]]}}}"#)
    #expect(config.servers["alpha"]?.toolProcesses == [["Echo-Plain.v2"], ["__mcp_echo__", "environment"]])
    #expect(config.servers["alpha"]?.maxProcesses == 3)
}

#if canImport(CryptoKit)
@Test func configDigestProtectsTheBytesTheChildActuallyLoads() throws {
    let fm = FileManager.default
    let parent = fm.temporaryDirectory.appendingPathComponent("wrapper-config-pin-\(UUID().uuidString)")
    try fm.createDirectory(at: parent, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: parent) }
    let path = parent.appendingPathComponent("fixture.json")
    let committed = Data(#"{"mcpServers":{"alpha":{"command":"first-fixture"}}}"#.utf8)
    let digest = Configuration.digest(of: committed)
    try committed.write(to: path)
    #expect(try Configuration.load(path: path.path, expectedDigest: digest).servers["alpha"]?.command == "first-fixture")
    try Data(#"{"mcpServers":{"alpha":{"command":"different-fixture"}}}"#.utf8).write(to: path, options: .atomic)
    #expect(throws: WrapperError.self) { try Configuration.load(path: path.path, expectedDigest: digest) }
    #expect(try Configuration.load(path: path.path).servers["alpha"]?.command == "different-fixture")
}
#endif

@Test(arguments: ["null", "{}", "[[]]", "[[1]]", #"[["x"],["x"]]"#,
                  #"[["x","x"]]"#, #"[[" "]]"#, #"[["x*"]]"#,
                  #"[["a"],["b"],["c"],["d"],["e"],["f"],["g"],["h"],["i"]]"#])
func rejectsInvalidDedicatedToolProcesses(groups: String) {
    do {
        _ = try parse("{\"mcpServers\":{\"alpha\":{\"command\":\"python3\",\"toolProcesses\":\(groups)}}}")
        Issue.record("Expected invalid toolProcesses to be rejected")
    } catch {
        #expect(String(describing: error).contains("'toolProcesses'"))
        #expect(!String(describing: error).contains("unknown fields"))
    }
}

@Test(arguments: [
    "", "not JSON", "[]", "{}", #"{"mcpServers":{}}"#,
    #"{"mcpServers":[],"extra":1}"#, #"{"mcpServers":{" ":{"command":"x"}}}"#,
    #"{"mcpServers":{"a":null}}"#, #"{"mcpServers":{"a":{"command":""}}}"#,
    #"{"mcpServers":{"a":{"command":2}}}"#, #"{"mcpServers":{"a":{"args":[]}}}"#,
    #"{"mcpServers":{"a":{"command":"x","unknown":true}}}"#,
    #"{"mcpServers":{"a":{"command":"x","args":[1]}}}"#,
    #"{"mcpServers":{"a":{"command":"x","args":null}}}"#,
    #"{"mcpServers":{"a":{"command":"x","env":{"TOKEN":2}}}}"#,
    #"{"mcpServers":{"a":{"command":"x","env":[]}}}"#,
    #"{"mcpServers":{"a":{"command":"x","cwd":42}}}"#,
    #"{"mcpServers":{"a":{"command":"x","cwd":""}}}"#,
    #"{"mcpServers":{"a":{"command":"x","cwd":"directory-that-does-not-exist"}}}"#,
    #"{"mcpServers":{"a":{"command":"x","env":{"BAD=KEY":"x"}}}}"#,
    #"{"mcpServers":{"a":{"command":"x\u0000"}}}"#,
    #"{"mcpServers":{"a":{"command":"x","args":["\u0000"]}}}"#,
    #"{"mcpServers":{"a":{"command":"x"}},"other":{}}"#,
])
func invalidConfiguration(json: String) {
    #expect(throws: WrapperError.self) { try parse(json) }
}

@Test func environmentAllowlistAndOverrides() {
    let env = ChildEnvironment.make(parent: ["PATH": "/bin", "HOME": "/home/test", "USER": "test",
        "LANG": "C", "LC_ALL": "C", "TERM": "dumb", "SHELL": "/bin/sh", "TMPDIR": "/tmp",
        "XDG_CONFIG_HOME": "/xdg", "SECRET": "do not inherit", "API_TOKEN": "secret", "PYTHONPATH": "untrusted"],
        overrides: ["PATH": "/custom", "EXPLICIT_SECRET": "intentionally configured"])
    #expect(env["PATH"] == "/custom")
    #expect(env["XDG_CONFIG_HOME"] == "/xdg")
    #expect(env["SECRET"] == nil && env["API_TOKEN"] == nil && env["PYTHONPATH"] == nil)
    #expect(env["EXPLICIT_SECRET"] == "intentionally configured")
    #expect(env.count == 10)
}

@Test(arguments: ["echo", "Echo-Plain.v2", "mcp_echo", "__mcp___suffix", "prefix__mcp_echo__", "__mcp_echo__suffix", "__mcp__", "__mcp_", "__mcp_echo_", "__mcp___"])
func namingIsExact(native: String) {
    #expect(ToolRegistry.exposedName(server: "Alpha-2.test", native: native) == "Alpha-2.test_\(native)")
}

@Test func specialNamesPreserveExactServerKey() {
    #expect(ToolRegistry.exposedName(server: "Alpha-2.test", native: "__mcp_echo__") == "__mcp_Alpha-2.test_echo__")
    #expect(ToolRegistry.exposedName(server: "beta", native: "__mcp_A__b__") == "__mcp_beta_A__b__")
}

private func tool(_ name: String) -> Tool {
    Tool(name: name, description: "description \(name)", inputSchema: ["type": "object"])
}

@Test func registryPreservesAllToolFields() throws {
    let json = ##"{"name":"__mcp_echo__","title":"Echo title","description":"exact\n  text","inputSchema":{"type":"object","$defs":{"item":{"type":"integer","minimum":2}},"properties":{"items":{"type":"array","items":{"$ref":"#/$defs/item"}}},"required":["items"],"additionalProperties":false},"outputSchema":{"type":"object","properties":{"answer":{"type":"number"}}},"annotations":{"title":"annotation title","readOnlyHint":true,"destructiveHint":false,"idempotentHint":true,"openWorldHint":false},"icons":[{"src":"data:image/png;base64,AA==","mimeType":"image/png","sizes":["16x16"]}],"_meta":{"vendor":{"nested":[1,true,"x"]}}}"##
    let original = try JSONDecoder().decode(Tool.self, from: Data(json.utf8))
    let registry = try ToolRegistry(discovered: [("alpha", [original])])
    let exposed = try #require(registry.tools.first)
    var expected = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    expected["name"] = "__mcp_alpha_echo__"
    let actual = try JSONSerialization.jsonObject(with: JSONEncoder().encode(exposed)) as! NSDictionary
    #expect(actual == expected as NSDictionary)
    #expect(try registry.source(for: exposed.name) == ToolSource(server: "alpha", nativeName: "__mcp_echo__"))
}

@Test func collisionsNameBothSources() {
    do {
        _ = try ToolRegistry(discovered: [("alpha", [tool("beta_echo")]), ("alpha_beta", [tool("echo")])])
        Issue.record("Expected collision")
    } catch {
        let message = String(describing: error)
        #expect(message.contains("Duplicate exposed name 'alpha_beta_echo'"))
        #expect(message.contains("server 'alpha' tool 'beta_echo'"))
        #expect(message.contains("server 'alpha_beta' tool 'echo'"))
    }
    #expect(throws: WrapperError.self) {
        try ToolRegistry(discovered: [("alpha", [tool("__mcp_beta_echo__")]), ("alpha_beta", [tool("__mcp_echo__")])])
    }
    #expect(throws: WrapperError.self) {
        try ToolRegistry(discovered: [("__mcp_alpha", [tool("echo__")]), ("alpha", [tool("__mcp_echo__")])])
    }
    #expect(throws: WrapperError.self) {
        try ToolRegistry(discovered: [("alpha", [tool("echo"), tool("echo")])])
    }
}

@Test func sharedNativeNamesHaveDistinctCaseSensitiveRoutes() throws {
    let registry = try ToolRegistry(discovered: [("alpha", [tool("Echo"), tool("echo")]), ("Alpha", [tool("Echo")])])
    #expect(registry.routes == [
        "alpha_Echo": ToolSource(server: "alpha", nativeName: "Echo"),
        "alpha_echo": ToolSource(server: "alpha", nativeName: "echo"),
        "Alpha_Echo": ToolSource(server: "Alpha", nativeName: "Echo"),
    ])
}

@Test(arguments: ["", "with space", "écho", "bad/slash", "__mcp_bad/slash__"])
func invalidFinalNames(name: String) {
    #expect(throws: WrapperError.self) { try ToolRegistry(discovered: [("alpha", [tool(name)])]) }
}

@Test(arguments: ["ordinary", "__mcp_echo__"])
func invalidServerKeysAffectBothNameForms(native: String) {
    #expect(throws: WrapperError.self) {
        try ToolRegistry(discovered: [("server with spaces", [tool(native)])])
    }
    #expect(throws: WrapperError.self) {
        try ToolRegistry(discovered: [("", [tool(native)])])
    }
}

@Test(arguments: [String(repeating: "a", count: 122), "__mcp_" + String(repeating: "a", count: 114) + "__"])
func exposedNameLengthIncludesTheServerKey(native: String) throws {
    let registry = try ToolRegistry(discovered: [("alpha", [tool(native)])])
    let expected = ToolRegistry.exposedName(server: "alpha", native: native)
    #expect(registry.tools.map(\.name) == [expected])
    #expect(expected.utf8.count == 128)
    #expect(throws: WrapperError.self) {
        try ToolRegistry(discovered: [("alpha1", [tool(native)])])
    }
}

private actor Pages {
    var requested: [String?] = []
    func fetch(_ cursor: String?) -> (tools: [Tool], nextCursor: String?) {
        requested.append(cursor)
        switch cursor {
        case nil: return ([tool("first")], "page2")
        case "page2": return ([], "page3")
        default: return ([tool("last")], nil)
        }
    }
}

@Test func paginationVisitsAllPagesIncludingEmptyPages() async throws {
    let pages = Pages()
    let tools = try await ToolDiscovery.allPages { await pages.fetch($0) }
    #expect(tools.map(\.name) == ["first", "last"])
    #expect(await pages.requested == [nil, "page2", "page3"])
}

@Test func paginationRejectsRepeatedCursor() async {
    await #expect(throws: WrapperError.self) {
        try await ToolDiscovery.allPages { _ in ([], "same") }
    }
}

private actor RecordedCall {
    var server: String?
    var parameters: CallTool.Parameters?
    func record(_ server: String, _ parameters: CallTool.Parameters) {
        self.server = server; self.parameters = parameters
    }
}

@Test func routingPreservesArgumentsMetadataAndCompleteResult() async throws {
    let registry = try ToolRegistry(discovered: [("alpha", [tool("__mcp_echo__")]), ("beta", [tool("plain")])])
    let recorder = RecordedCall()
    let typedResult = CallTool.Result(content: [.text(text: "full result", annotations: nil, _meta: .init(additionalFields: ["content-key": "value"]))],
                                 structuredContent: ["nested": ["array": [1, true, "x"]]],
                                 isError: false, _meta: .init(additionalFields: ["result-key": ["deep": 42]]))
    let result = try JSONDecoder().decode(ToolCallResult.self, from: JSONEncoder().encode(typedResult))
    let router = ToolRouter(registry: registry) { server, parameters in
        await recorder.record(server, parameters)
        return result
    }
    let arguments: [String: Value] = ["literal": "$HOME; `command`", "object": ["array": [1, .null, true]]]
    let input = CallTool.Parameters(name: "__mcp_alpha_echo__", arguments: arguments, meta: .init(additionalFields: ["vendor": "kept"]))
    #expect(try await router.call(input) == result)
    #expect(await recorder.server == "alpha")
    #expect(await recorder.parameters == .init(name: "__mcp_echo__", arguments: arguments, meta: input._meta))
    _ = try await router.call(.init(name: "beta_plain"))
    #expect(await recorder.server == "beta")
    #expect(await recorder.parameters == .init(name: "plain"))
    await #expect(throws: MCPError.self) { try await router.call(.init(name: "plain")) }
    await #expect(throws: MCPError.self) { try await router.call(.init(name: "missing")) }
}

@Test func downstreamFailureBecomesToolErrorWithoutRawPayload() async throws {
    let registry = try ToolRegistry(discovered: [("alpha", [tool("plain")])])
    let router = ToolRouter(registry: registry) { _, _ in throw WrapperError("sensitive downstream payload") }
    let result = try await router.call(.init(name: "alpha_plain"))
    #expect(result.isError == true)
    let encoded = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
    #expect(encoded.contains("alpha"))
    #expect(!encoded.contains("sensitive downstream payload"))
}

@Test func cliDefaultsAndCustomOptions() throws {
    let defaults = try Options.parse([])
    #expect(defaults.config == "mcp-config.json" && defaults.host == "127.0.0.1")
    #expect(defaults.port == 3000 && defaults.endpoint == "/mcp")
    let options = try Options.parse(["--config", "custom.json", "--host", "::1", "--port", "4321", "--endpoint", "/tools"])
    #expect(options.config == "custom.json" && options.host == "::1")
    #expect(options.port == 4321 && options.endpoint == "/tools")
    #expect(try Options.parse(["--help"]).help)
}

@Test(arguments: [["--unknown"], ["--port"], ["--port", "0"], ["--port", "65536"], ["--port", "abc"],
                  ["--config", "--host"], ["--endpoint", "mcp"], ["--endpoint", "/mcp?x"], ["--endpoint", "/bad path"],
                  ["--host", "0.0.0.0"], ["--host", "0.0.0.0", "--allow-remote"], ["--host", "example.com"]])
func cliRejectsInvalidOrUnauthenticatedOptions(args: [String]) {
    #expect(throws: WrapperError.self) { try Options.parse(args) }
}

@Test(arguments: [
    #""maxProcesses":0"#, #""maxProcesses":33"#, #""maxProcesses":true"#,
    #""maxProcesses":1.5"#, #""maxProcesses":1,"toolProcesses":[["echo"]]"#,
    #""queueLimit":-1"#, #""queueLimit":4097"#, #""queueLimit":null"#,
    #""queueWaitSeconds":0"#, #""queueWaitSeconds":3601"#,
    #""scaleUpDelayMilliseconds":-1"#, #""scaleUpDelayMilliseconds":60001"#,
])
func invalidPoolConfiguration(fields: String) {
    #expect(throws: WrapperError.self) {
        try parse("{\"mcpServers\":{\"fixture\":{\"command\":\"ignored\",\(fields)}}}")
    }
}

@Test func poolConfigBoundsAndExactXcodeKey() throws {
    let config = try parse(#"{"mcpServers":{"Xcode":{"command":"fixture","maxProcesses":32,"queueLimit":0,"queueWaitSeconds":3600,"scaleUpDelayMilliseconds":60000},"xcode":{"command":"fixture","maxProcesses":1}}}"#)
    let server = try #require(config.servers["Xcode"])
    #expect(server.maxProcesses == 32 && server.queueLimit == 0)
    #expect(server.queueWaitSeconds == 3600 && server.scaleUpDelayMilliseconds == 60000)
    #expect(throws: WrapperError.self) {
        try parse(#"{"mcpServers":{"xcode":{"command":"fixture","maxProcesses":2}}}"#)
    }
    #expect(throws: WrapperError.self) {
        try parse(#"{"mcpServers":{"xcode":{"command":"fixture","toolProcesses":[["echo"]]}}}"#)
    }
}

@Test func statusFileRequiresAbsoluteDestination() throws {
    #expect(try Options.parse([]).statusFile == nil)
    #expect(try Options.parse(["--status-file", "/tmp/wrapper.json"]).statusFile == "/tmp/wrapper.json")
    #expect(throws: WrapperError.self) { try Options.parse(["--status-file", "wrapper.json"]) }
}
