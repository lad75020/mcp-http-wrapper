#if os(macOS)
import AppKit
import ServiceManagement
import SwiftUI

@MainActor
final class MenuLifecycle: NSObject, NSApplicationDelegate {
    let model = MenuModel(launchStore: MenuLaunchStore(
        url: URL.applicationSupportDirectory
            .appendingPathComponent("com.mcp-http-wrapper.menu", isDirectory: true)
            .appendingPathComponent("launch-settings.json")
    ))

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.restoreOnLaunch()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.persistBeforeStop() else {
            let alert = NSAlert()
            alert.messageText = "Could not save before quitting"
            alert.informativeText = model.error ?? "Check the configuration and try again."
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return .terminateCancel
        }
        guard model.phase != .stopped else { return .terminateNow }
        model.stop { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

@main
struct WrapperMenuApp: App {
    @NSApplicationDelegateAdaptor(MenuLifecycle.self) private var lifecycle

    var body: some Scene {
        MenuBarExtra("MCP Wrapper", systemImage: "point.3.connected.trianglepath.dotted") {
            MenuContent(model: lifecycle.model)
                .frame(width: 496, height: 565)
        }.menuBarExtraStyle(.window)
    }
}

private struct MenuContent: View {
    enum Tab: String, CaseIterable { case service = "Service", servers = "Servers" }
    @ObservedObject var model: MenuModel
    @State private var tab: Tab = .service
    @State private var draft: ServerDraft?
    @State private var removeName: String?
    @State private var confirmDiscard = false
    @State private var confirmStop = false

    var body: some View {
        Group {
            if let draft {
                ServerEditor(draft: draft) { value in
                    try model.update(name: value.name, entry: value.entry(), replacing: value.originalName)
                    self.draft = nil
                } cancel: {
                    self.draft = nil
                }.id(draft.id)
            } else {
                overview
            }
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if tab == .service { servicePanel } else { serversPanel }
            Divider()
            footer
        }
        .alert("Discard unsaved changes?", isPresented: $confirmDiscard) {
            Button("Discard Changes", role: .destructive) { model.reload() }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Stop this wrapper?", isPresented: $confirmStop) {
            Button("Stop Wrapper", role: .destructive) {
                if model.persistBeforeStop() { model.stop() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(model.isLaunchArmed
                 ? "This disconnects HTTP clients and cancels outstanding calls. Auto-start stays armed for the next app launch."
                 : "This disconnects HTTP clients and cancels outstanding calls.")
        }
        .alert("Remove \(removeName ?? "server")?", isPresented: Binding(
            get: { removeName != nil }, set: { if !$0 { removeName = nil } }
        ), presenting: removeName) { name in
            Button("Remove from Draft", role: .destructive) { model.remove(name); removeName = nil }
            Button("Cancel", role: .cancel) { removeName = nil }
        } message: { _ in Text("The removal is saved by Save JSON, Stop Wrapper, or Quit.") }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("MCP Wrapper", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.title2.bold())
                Spacer()
                Label(model.phase.rawValue, systemImage: model.phase == .running ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(model.phase == .running ? Color.green : Color.secondary)
                    .font(.callout)
            }
            Picker("View", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
        }.padding()
    }

    private var servicePanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Local HTTP endpoint").font(.headline)
                HStack {
                    TextField("Port", text: $model.port).frame(width: 105)
                    TextField("MCP path", text: $model.endpoint)
                }.disabled(model.phase != .stopped)
                Text(model.endpointText).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                HStack {
                    if model.phase == .stopped {
                        Button("Start Wrapper", action: model.start).buttonStyle(.borderedProminent)
                            .disabled(model.config?.original == nil || model.dirty)
                    } else {
                        Button("Stop Wrapper") { confirmStop = true }
                            .disabled(model.phase == .stopping)
                    }
                    if model.phase == .starting || model.phase == .stopping { ProgressView().controlSize(.small) }
                    Spacer()
                }
                Text(launchStatus)
                    .font(.caption).foregroundStyle(.secondary)
                if model.isLaunchArmed {
                    Button("Open Login Items Settings") { SMAppService.openSystemSettingsLoginItems() }
                        .font(.caption)
                }
                Divider()
                Text("Live Queues").font(.headline)
                if let status = model.status {
                    ForEach(status.pools) { PoolRow(pool: $0) }
                } else {
                    Text(model.phase == .stopped
                         ? "Open or create a configuration in Servers, save any edits, then start the wrapper."
                         : "Waiting for the local wrapper to report readiness…")
                        .foregroundStyle(.secondary)
                }
            }.padding().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var launchStatus: String {
        guard model.isLaunchArmed else { return "Auto-start is off. Start Wrapper to arm this configuration." }
        return "Auto-start is armed. Keep MCP Wrapper in macOS Login Items to start at login."
    }

    private var serversPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("Open JSON…") { model.chooseConfig(new: false) }.keyboardShortcut("o")
                    Button("New JSON…") { model.chooseConfig(new: true) }
                }.disabled(model.phase != .stopped || model.dirty)
                if let config = model.config {
                    Text(config.url.path).font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary).textSelection(.enabled)
                    Divider()
                    HStack {
                        Text("Stdio Servers").font(.headline)
                        Spacer()
                        Button { draft = ServerDraft() } label: { Label("Add Server", systemImage: "plus") }
                            .keyboardShortcut("n")
                    }
                    if model.document.mcpServers.isEmpty {
                        Text("Add at least one server before saving.").foregroundStyle(.secondary)
                    }
                    ForEach(model.document.mcpServers.keys.sorted(), id: \.self) { name in
                        if let entry = model.document.mcpServers[name] {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(name).font(.headline)
                                    Text(entry.command).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Button("Edit") { draft = ServerDraft(name: name, entry: entry) }
                                Button(role: .destructive) { removeName = name } label: {
                                    Image(systemName: "minus.circle")
                                }.accessibilityLabel("Remove \(name)").help("Remove \(name)")
                            }
                            .padding(9).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                } else {
                    Label("No configuration selected", systemImage: "doc.badge.plus").font(.headline)
                    Text("Choose a wrapper JSON file or create one. Opening a file does not run its commands.")
                        .foregroundStyle(.secondary)
                }
            }.padding().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.red)
            } else if let notice = model.notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Save JSON", action: model.save).keyboardShortcut("s")
                    .disabled(model.config?.original == nil && (!model.dirty || model.document.mcpServers.isEmpty))
                if model.dirty {
                    Button("Discard…") { confirmDiscard = true }
                    Text("Unsaved edits").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
            }
        }.padding()
    }
}

private struct PoolRow: View {
    let pool: ServiceStatus.Pool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(pool.server).font(.headline)
                Text(pool.lane).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if pool.starting > 0 { Text("Starting: \(pool.starting)").font(.caption) }
            }
            Text("Ready \(pool.workers)/\(pool.maxWorkers)   ·   Active \(pool.active)   ·   Queued \(pool.queued)/\(pool.queueLimit)")
                .font(.callout).monospacedDigit()
            HStack {
                Text("Oldest: \(pool.queued > 0 ? "\(pool.oldestWaitMilliseconds) ms" : "—")")
                Text("Last dispatch: \(pool.lastWaitMilliseconds.map { "\($0) ms" } ?? "—")")
            }.font(.caption).foregroundStyle(.secondary).monospacedDigit()
            if let rejected = pool.rejected, let expired = pool.expired, rejected > 0 || expired > 0 {
                Text("Rejected: \(rejected)   ·   Expired: \(expired)").font(.caption).monospacedDigit()
            }
        }
        .padding(9).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }
}
#else
@main
struct WrapperMenuApp {
    static func main() { print("MCP Wrapper Menu requires macOS.") }
}
#endif
