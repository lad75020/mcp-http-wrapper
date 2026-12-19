#if os(macOS)
import AppKit
import Darwin
import Foundation
import MCPHTTPWrapperCore
import UniformTypeIdentifiers

struct ServiceStatus: Decodable, Equatable {
    struct Pool: Decodable, Equatable, Identifiable {
        struct ID: Hashable { let server: String; let lane: String }
        var id: ID { ID(server: server, lane: lane) }
        let server: String
        let lane: String
        let workers: Int
        let maxWorkers: Int
        let active: Int
        let starting: Int
        let queued: Int
        let queueLimit: Int
        let oldestWaitMilliseconds: Int
        let lastWaitMilliseconds: Int?
        let rejected: Int?
        let expired: Int?
    }

    let pid: Int32
    let ready: Bool
    let pools: [Pool]
}

@MainActor
final class MenuModel: ObservableObject {
    enum Phase: String { case stopped = "Stopped", starting = "Starting", running = "Running", stopping = "Stopping" }

    @Published private(set) var phase: Phase = .stopped
    @Published private(set) var status: ServiceStatus?
    @Published private(set) var config: ConfigFile?
    @Published private(set) var document = ConfigDocument()
    @Published private(set) var dirty = false
    @Published private(set) var isLaunchArmed = false
    @Published var port = "3000"
    @Published var endpoint = "/mcp"
    @Published var notice: String?
    @Published var error: String?
    private var service: Process?
    private var statusDirectory: URL?
    private var monitor: Task<Void, Never>?
    private var onStop: (() -> Void)?
    private let executableURL: URL?
    private let runParent: URL?
    private let launchStore: MenuLaunchStore?
    private var didRestore = false
    private var selectedConfigPath: String?
    private var authorizedDigest: String?

    init(executableURL: URL? = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("mcp-http-wrapper"),
         runParent: URL? = nil, launchStore: MenuLaunchStore? = nil) {
        self.executableURL = executableURL
        self.runParent = runParent
        self.launchStore = launchStore
    }

    var endpointText: String { "http://127.0.0.1:\(port)\(endpoint)" }

    func restoreOnLaunch() {
        guard !didRestore else { return }
        didRestore = true
        guard phase == .stopped, config == nil, let launchStore else { return }
        let settings: MenuLaunchStore.Settings
        do {
            guard let saved = try launchStore.load() else { return }
            _ = try Options.parse(["--port", saved.port, "--endpoint", saved.endpoint])
            settings = saved
        } catch {
            self.error = "Could not read valid launch settings. Open a JSON configuration and check the port and MCP path."
            return
        }
        port = settings.port
        endpoint = settings.endpoint
        guard let path = settings.configPath else { return }
        selectedConfigPath = path
        authorizedDigest = settings.configDigest
        guard path.hasPrefix("/"), !path.contains("\0") else {
            error = "The saved configuration path is invalid. Choose the JSON file again."
            return
        }
        let loaded: (ConfigFile, ConfigDocument)
        do {
            loaded = try ConfigFile.open(URL(fileURLWithPath: path))
        } catch {
            self.error = "The saved JSON is missing, unreadable, or invalid. Fix the file and open it again."
            return
        }
        if let authorizedDigest, Self.digest(of: loaded.0) != authorizedDigest {
            error = "The saved JSON changed outside the app. Open it again, review it, then click Start Wrapper."
            return
        }
        (config, document) = loaded
        isLaunchArmed = authorizedDigest != nil
        if isLaunchArmed { launch(explicit: false) }
    }

    func chooseConfig(new: Bool) {
        guard phase == .stopped, !dirty else { return }
        let panel: NSSavePanel = new ? NSSavePanel() : NSOpenPanel()
        panel.title = new ? "Create Wrapper Configuration" : "Open Wrapper Configuration"
        panel.allowedContentTypes = [.json]
        if let open = panel as? NSOpenPanel {
            open.canChooseDirectories = false
            open.allowsMultipleSelection = false
        } else {
            panel.nameFieldStringValue = "mcp-config.json"
        }
        if #available(macOS 14, *) { NSApp.activate() }
        else { NSApp.activate(ignoringOtherApps: true) }
        panel.begin { [weak self] result in
            guard result == .OK, let url = panel.url else { return }
            self?.load(url, new: new)
        }
    }

    func load(_ url: URL, new: Bool) {
        guard phase == .stopped, !dirty else { return }
        if let launchStore, url.standardizedFileURL.resolvingSymlinksInPath() == launchStore.url.resolvingSymlinksInPath() {
            error = "Choose a separate JSON file for the server configuration."
            return
        }
        do {
            if new {
                config = try ConfigFile.new(url)
                document = ConfigDocument()
            } else {
                (config, document) = try ConfigFile.open(url)
            }
            if selectedConfigPath != config?.url.path || config.flatMap(Self.digest(of:)) != authorizedDigest {
                authorizedDigest = nil
                isLaunchArmed = false
            }
            selectedConfigPath = config?.url.path
            notice = new ? "Add a server, then save the configuration." : "Configuration opened."
            error = nil
        } catch { self.error = "Could not open the configuration. Choose a readable, valid JSON file or an unused filename." }
    }

    func reload() {
        guard let config else { return }
        do {
            if config.original == nil {
                document = ConfigDocument()
            } else {
                (self.config, document) = try ConfigFile.open(config.url)
            }
            if self.config.flatMap(Self.digest(of:)) != authorizedDigest {
                authorizedDigest = nil
                isLaunchArmed = false
            }
            dirty = false
            notice = "Edits discarded."
            error = nil
        } catch { self.error = "Could not reload the configuration. Restore a readable, valid JSON file and try again." }
    }

    func update(name: String, entry: ServerEntry, replacing previous: String?) throws {
        guard let config else { throw WrapperError("Open or create a configuration first.") }
        guard name == previous || document.mcpServers[name] == nil else {
            throw WrapperError("A server named '\(name)' already exists.")
        }
        var candidate = document
        if let previous { candidate.mcpServers.removeValue(forKey: previous) }
        candidate.mcpServers[name] = entry
        _ = try candidate.encoded(at: config.url)
        if candidate != document { document = candidate; dirty = true; notice = nil; error = nil }
    }

    func remove(_ name: String) {
        if document.mcpServers.removeValue(forKey: name) != nil { dirty = true; notice = nil; error = nil }
    }

    func save() {
        guard let config, dirty || config.original != nil else { return }
        do {
            if dirty { try saveConfigEdits() }
            else { try Self.verifyUnchanged(config) }
            _ = try Options.parse(endpointArguments)
            try persistLaunchSettings(digest: authorizedDigest)
            error = nil
            notice = phase == .stopped ? "Configuration saved." : "Configuration saved. Stop and start to apply changes."
        } catch {
            notice = nil
            self.error = Self.message(error)
        }
    }

    func persistBeforeStop() -> Bool {
        do {
            _ = try Options.parse(endpointArguments)
            if dirty { try saveConfigEdits() }
            try persistLaunchSettings(digest: authorizedDigest)
            error = nil
            return true
        } catch {
            notice = nil
            self.error = Self.message(error)
            return false
        }
    }

    private func saveConfigEdits() throws {
        guard var config else { throw WrapperError("Open or create a configuration first.") }
        do {
            _ = try document.encoded(at: config.url)
        } catch {
            throw WrapperError("The configuration edits are invalid. Correct them or discard them before trying again.")
        }
        if config.original != nil { try Self.verifyUnchanged(config) }
        let wasAuthorized = authorizedDigest != nil && authorizedDigest == Self.digest(of: config)
        do {
            try config.save(document)
        } catch {
            throw WrapperError("Could not save the JSON. Check whether the file changed on disk and whether its folder is writable.")
        }
        self.config = config
        dirty = false
        if wasAuthorized {
            authorizedDigest = Self.digest(of: config)
            isLaunchArmed = false
        }
    }

    private var endpointArguments: [String] { ["--port", port, "--endpoint", endpoint] }

    private static func digest(of config: ConfigFile) -> String? {
        config.original.map(MenuLaunchStore.digest)
    }

    private func persistLaunchSettings(digest: String?) throws {
        guard let launchStore else { return }
        do {
            try launchStore.save(.init(port: port, endpoint: endpoint, configPath: selectedConfigPath, configDigest: digest))
        } catch {
            throw WrapperError("Could not save launch settings. Check that the app’s Application Support folder is writable and try again.")
        }
        authorizedDigest = digest
        isLaunchArmed = digest != nil && config.flatMap(Self.digest(of:)) == digest
    }

    private static func verifyUnchanged(_ config: ConfigFile) throws {
        do { try config.verifyUnchanged() }
        catch {
            throw WrapperError("The JSON is missing, unreadable, or changed on disk. Restore the original, or discard any unsaved edits and reopen a valid file.")
        }
    }

    func start() {
        launch(explicit: true)
    }

    private func launch(explicit: Bool) {
        guard phase == .stopped, !dirty, let config, let original = config.original else { return }
        do {
            let arguments = ["--config", config.url.path] + endpointArguments
            let options = try Options.parse(arguments)
            try Self.verifyUnchanged(config)
            do { _ = try ConfigDocument.decode(original, at: config.url) }
            catch { throw WrapperError("The JSON configuration is invalid. Check its server settings and working directories.") }
            guard let executable = executableURL,
                  FileManager.default.isExecutableFile(atPath: executable.path) else {
                throw WrapperError("The wrapper executable is missing. Open the packaged MCP Wrapper.app.")
            }
            try Self.checkLoopbackPort(options.port)
            let process = Process()
            let manager = FileManager.default
            let parent = try runParent ?? manager.url(for: .cachesDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            let directory = parent.appendingPathComponent("mcp-wrapper-run-\(UUID().uuidString)", isDirectory: true)
            try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let statusFile = directory.appendingPathComponent("status.json")
            process.executableURL = executable
            process.currentDirectoryURL = config.url.deletingLastPathComponent()
            process.arguments = arguments + ["--status-file", statusFile.path]
            var environment = ProcessInfo.processInfo.environment
            let home = manager.homeDirectoryForCurrentUser.path
            environment["PATH"] = [environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin", "\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"].joined(separator: ":")
            let digest = MenuLaunchStore.digest(original)
            environment[Configuration.expectedDigestEnvironmentKey] = digest
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { [weak self] finished in
                let code = finished.terminationStatus
                Task { @MainActor in self?.didExit(code) }
            }
            do {
                if explicit { try persistLaunchSettings(digest: digest) }
                try Self.verifyUnchanged(config)
                try process.run()
            }
            catch {
                try? manager.removeItem(at: directory)
                throw error
            }
            service = process
            statusDirectory = directory
            phase = .starting
            status = nil
            notice = nil
            error = nil
            let pid = process.processIdentifier
            monitor = Task { [weak self] in
                while !Task.isCancelled {
                    let snapshot = await Task.detached(priority: .utility) {
                        guard let data = try? Data(contentsOf: statusFile) else { return nil as ServiceStatus? }
                        return try? JSONDecoder().decode(ServiceStatus.self, from: data)
                    }.value
                    guard !Task.isCancelled, let self else { return }
                    if let snapshot, snapshot.pid == pid, snapshot.ready, self.phase != .stopping {
                        self.status = snapshot
                        self.phase = .running
                    }
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                }
            }
        } catch { self.error = Self.message(error) }
    }

    private static func checkLoopbackPort(_ port: Int) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw WrapperError("Could not check the local port. Try Start Wrapper again.") }
        defer { close(descriptor) }
        var reuse: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw WrapperError("Could not check the local port. Try Start Wrapper again.")
        }
        let length = socklen_t(MemoryLayout<sockaddr_in>.size)
        var address = sockaddr_in(sin_len: UInt8(length), sin_family: sa_family_t(AF_INET),
                                  sin_port: UInt16(port).bigEndian, sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")),
                                  sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, length) }
        }
        guard result == 0, listen(descriptor, 1) == 0 else {
            if errno == EADDRINUSE {
                throw WrapperError("Port \(port) on 127.0.0.1 is already in use. Free the port or choose another one, then click Start Wrapper.")
            }
            throw WrapperError("Could not bind to port \(port) on 127.0.0.1. Check the port and try again.")
        }
    }

    func stop(onFinish: (() -> Void)? = nil) {
        guard let service else { onFinish?(); return }
        if let onFinish { onStop = onFinish }
        guard phase != .stopping else { return }
        phase = .stopping
        if service.isRunning { service.terminate() }
    }

    private func didExit(_ code: Int32) {
        let expected = phase == .stopping
        monitor?.cancel()
        monitor = nil
        service = nil
        if let statusDirectory { try? FileManager.default.removeItem(at: statusDirectory) }
        statusDirectory = nil
        status = nil
        phase = .stopped
        if !expected {
            error = "The wrapper exited (\(code)). Check the port, executable paths, and downstream startup. The CLI reports startup diagnostics in Terminal."
        }
        let completion = onStop
        onStop = nil
        completion?()
    }

    static func message(_ error: Error) -> String {
        (error as? WrapperError)?.description ?? error.localizedDescription
    }
}
#endif
