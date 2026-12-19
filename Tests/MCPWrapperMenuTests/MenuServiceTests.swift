#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import MCPWrapperMenu

@MainActor
@Test func configEditorAndOwnedServiceLifecycle() async throws {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let binary = ProcessInfo.processInfo.environment["MCP_WRAPPER_TEST_EXECUTABLE"].map { URL(fileURLWithPath: $0) }
        ?? root.appendingPathComponent(".build/debug/mcp-http-wrapper")
    try #require(fm.isExecutableFile(atPath: binary.path))
    let folder = fm.temporaryDirectory.appendingPathComponent("wrapper-menu-flow-\(UUID().uuidString)")
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }

    let configURL = folder.appendingPathComponent("fixture.json")
    let model = MenuModel(executableURL: binary, runParent: folder)
    model.load(configURL, new: true)
    let cwd = root.appendingPathComponent("Fixtures").path
    let entry = ServerEntry(command: "python3", args: ["-B", "alpha_server.py"], cwd: cwd,
                            toolProcesses: [["Echo-Plain.v2"]], maxProcesses: 3, queueLimit: 4)
    try model.update(name: "alpha", entry: entry, replacing: nil)
    model.save()
    #expect(model.error == nil && !model.dirty)
    #expect(try ConfigFile.open(configURL).1.mcpServers["alpha"] == entry)

    model.port = try String(freeMenuPort())
    model.start()
    do {
        try await waitFor { model.phase == .running || model.error != nil }
        #expect(model.phase == .running, "Wrapper startup error: \(model.error ?? "none")")
        let rows = try #require(model.status?.pools)
        #expect(rows.map(\.lane) == ["general", "dedicated-1"])
        #expect(rows.map(\.maxWorkers) == [2, 1])
        #expect(rows.allSatisfy { $0.workers == 1 && $0.queueLimit == 4 })
        model.stop()
        try await waitFor { model.phase == .stopped }
    } catch {
        model.stop()
        try? await waitFor { model.phase == .stopped }
        throw error
    }
    #expect(try fm.contentsOfDirectory(atPath: folder.path) == ["fixture.json"])

    try model.update(name: "beta", entry: ServerEntry(command: "python3", args: ["-B", "beta_server.py"], cwd: cwd), replacing: nil)
    model.remove("alpha")
    model.save()
    #expect(try ConfigFile.open(configURL).1.mcpServers.keys.sorted() == ["beta"])
}

@MainActor
@Test func reopenedAppStartsOnceWithSavedConfigurationAndEndpoint() async throws {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let binary = ProcessInfo.processInfo.environment["MCP_WRAPPER_TEST_EXECUTABLE"].map { URL(fileURLWithPath: $0) }
        ?? root.appendingPathComponent(".build/debug/mcp-http-wrapper")
    try #require(fm.isExecutableFile(atPath: binary.path))
    let folder = fm.temporaryDirectory.appendingPathComponent("wrapper-autostart-\(UUID().uuidString)")
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    let configURL = folder.appendingPathComponent("fixture.json")
    let settings = folder.appendingPathComponent("preferences.json")
    let launchStore = MenuLaunchStore(url: settings)
    let port = try String(freeMenuPort())
    let endpoint = "/restored-mcp"
    func makeModel() -> MenuModel { MenuModel(executableURL: binary, runParent: folder, launchStore: launchStore) }
    let first = makeModel()
    let unarmed = makeModel()
    let competitor = makeModel()
    let reopened = makeModel()
    do {
        first.load(configURL, new: true)
        var entry = ServerEntry(command: "python3", args: ["-B", "alpha_server.py"],
                                env: ["FIXTURE_TEST_VALUE": "fixture-protected-payload"],
                                cwd: root.appendingPathComponent("Fixtures").path,
                                toolProcesses: [["Echo-Plain.v2"]], maxProcesses: 3, queueLimit: 4,
                                queueWaitSeconds: 7, scaleUpDelayMilliseconds: 450)
        try first.update(name: "alpha", entry: entry, replacing: nil)
        first.port = port
        first.endpoint = endpoint
        first.save()
        unarmed.restoreOnLaunch()
        #expect(unarmed.phase == .stopped && unarmed.status == nil)
        #expect(unarmed.config?.url == configURL.standardizedFileURL)

        first.start()
        try await waitFor { first.phase == .running || first.error != nil }
        try #require(first.phase == .running, "First startup error: \(first.error ?? "none")")
        let firstPID = try #require(first.status?.pid)

        competitor.restoreOnLaunch()
        try await waitFor { competitor.error != nil }
        #expect(competitor.phase == .stopped && competitor.status == nil)
        #expect(first.status?.pid == firstPID)
        #expect(try fm.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("mcp-wrapper-run-") }.count == 1)

        entry.queueLimit = 12
        try first.update(name: "alpha", entry: entry, replacing: "alpha")
        try #require(first.dirty && first.persistBeforeStop())
        first.stop()
        try await waitFor { first.phase == .stopped }
        #expect(try ConfigFile.open(configURL).1.mcpServers["alpha"] == entry)
        #expect(!(try String(contentsOf: settings, encoding: .utf8)).contains("fixture-protected-payload"))
        let permissions = try fm.attributesOfItem(atPath: settings.path)[.posixPermissions] as? NSNumber
        #expect(permissions?.intValue == 0o600)

        reopened.restoreOnLaunch()
        reopened.restoreOnLaunch()
        try await waitFor { reopened.phase == .running || reopened.error != nil }
        try #require(reopened.phase == .running, "Restored startup error: \(reopened.error ?? "none")")
        #expect(reopened.status?.pid != firstPID)
        #expect(reopened.port == port && reopened.endpoint == endpoint)
        #expect(reopened.document.mcpServers["alpha"] == entry)
        #expect(reopened.status?.pools.allSatisfy { $0.queueLimit == 12 } == true)
        let url = try #require(URL(string: reopened.endpointText))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 2
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"relaunch-fixture","version":"1"}}}"#.utf8)
        let (_, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(try fm.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("mcp-wrapper-run-") }.count == 1)
        reopened.stop()
        try await waitFor { reopened.phase == .stopped }

        // A replaced file must not cause unreviewed downstream commands to run at login.
        entry.queueLimit = 3
        try ConfigDocument(mcpServers: ["alpha": entry]).encoded(at: configURL).write(to: configURL, options: .atomic)
        let changed = makeModel()
        changed.restoreOnLaunch()
        #expect(changed.phase == .stopped && changed.status == nil && changed.error != nil)
    } catch {
        for model in [first, unarmed, competitor, reopened] { model.stop() }
        try? await waitFor { [first, unarmed, competitor, reopened].allSatisfy { $0.phase == .stopped } }
        throw error
    }
}

@MainActor
private func waitFor(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(8)
    while !predicate() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
    try #require(predicate(), "Timed out waiting for menu service state")
}

private func freeMenuPort() throws -> UInt16 {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw POSIXError(.ENETDOWN) }
    defer { close(descriptor) }
    var address = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                              sin_port: 0, sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")),
                              sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let status = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
            guard bind(descriptor, socketAddress, length) == 0 else { return Int32(-1) }
            return getsockname(descriptor, socketAddress, &length)
        }
    }
    guard status == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
    return UInt16(bigEndian: address.sin_port)
}
#endif
