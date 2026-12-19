#if os(macOS)
import Foundation
import Testing
@testable import MCPWrapperMenu

@Suite("Menu configuration")
struct ConfigDocumentTests {
    private func inFixture(_ body: (URL, URL) throws -> Void) throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("wrapper-menu-test-\(UUID().uuidString)")
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        try body(directory, directory.appendingPathComponent("fixture.json"))
    }

    @Test func roundTripPersistsPoolOptionsAndExactArgumentStrings() throws {
        try inFixture { directory, url in
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("parts"), withIntermediateDirectories: false)
            let entry = ServerEntry(command: "fixture", args: ["--argument with spaces", "", "a=b"],
                                    env: ["EXAMPLE": "line one\nline two"], cwd: "parts",
                                    toolProcesses: [["health"]], maxProcesses: 4, queueLimit: 10,
                                    queueWaitSeconds: 7, scaleUpDelayMilliseconds: 300)
            let doc = ConfigDocument(mcpServers: ["fixture": entry])
            var file = try ConfigFile.new(url)
            try file.save(doc)
            let (opened, decoded) = try ConfigFile.open(url)
            #expect(decoded == doc)
            try opened.verifyUnchanged()
            let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
            #expect(permissions?.intValue == 0o600)
        }
    }

    @Test func neverClobbersConcurrentChangeOrNewlyCreatedFilename() throws {
        try inFixture { _, url in
            let doc = ConfigDocument(mcpServers: ["fixture": ServerEntry(command: "fixture")])
            var file = try ConfigFile.new(url)
            let sentinel = Data("independent writer".utf8)
            try sentinel.write(to: url)
            #expect(throws: (any Error).self) { try file.save(doc) }
            #expect(try Data(contentsOf: url) == sentinel)
            try doc.encoded(at: url).write(to: url)
            var opened = try ConfigFile.open(url).0
            try sentinel.write(to: url)
            #expect(throws: (any Error).self) { try opened.save(doc) }
            #expect(try Data(contentsOf: url) == sentinel)
        }
    }

    @Test func editorPreservesArgumentsAndRejectsDuplicateVariables() throws {
        var draft = ServerDraft(name: "fixture", entry: ServerEntry(command: "fixture", args: ["", "contains spaces"]))
        #expect(try draft.entry().args == ["", "contains spaces"])
        draft.environment = [.init(key: "EXAMPLE", value: "one"), .init(key: "EXAMPLE", value: "two")]
        #expect(throws: (any Error).self) { try draft.entry() }
    }
}
#endif
