import AppKit
import Foundation
import SwiftUI
import Darwin

@MainActor
final class AgentConnections: ObservableObject {
    static let shared = AgentConnections()
    @Published private(set) var connected: Set<AgentProvider> = []
    @Published private(set) var seen: Set<AgentProvider> = []
    private var folders: [AgentProvider: URL] = [:]
    private var connecting = false

    private init() {
        for provider in [AgentProvider.codex, .claude] {
            guard let data = UserDefaults.standard.data(forKey: bookmarkKey(provider)) else { continue }
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale),
                  url.startAccessingSecurityScopedResource() else { continue }
            folders[provider] = url
            connected.insert(provider)
            if stale, let refreshed = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
                UserDefaults.standard.set(refreshed, forKey: bookmarkKey(provider))
            }
        }
    }

    private func bookmarkKey(_ provider: AgentProvider) -> String { "agentConnection.\(provider.rawValue).bookmark" }
    private func configName(_ provider: AgentProvider) -> String { provider == .codex ? "hooks.json" : "settings.json" }
    private var helper: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/AgentBridge") }
    private func command(_ provider: AgentProvider) -> String {
        AgentHookSupport.command(executable: helper.path, provider: provider)
    }

    func markSeen(_ provider: AgentProvider) { if connected.contains(provider) { seen.insert(provider) } }

    func toggle(_ provider: AgentProvider) {
        if connected.contains(provider) { disconnect(provider); return }
        guard !connecting else { return }
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            showError("Agent bridge unavailable", "Install the fork's DMG in Applications and launch it again.")
            return
        }
        // App Sandbox: explicitly grant just the selected harness configuration folder.
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.title = "Connect \(provider.label)"
        let expected = provider == .codex ? ".codex" : ".claude"
        panel.message = "Select your \(provider.label) configuration folder (normally ~/" + expected + "). Boring Notch adds only its own hooks."
        panel.prompt = "Connect"
        let homePath = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        let defaultFolder = URL(fileURLWithPath: homePath, isDirectory: true).appendingPathComponent(expected, isDirectory: true)
        panel.directoryURL = FileManager.default.fileExists(atPath: defaultFolder.path) ? defaultFolder : defaultFolder.deletingLastPathComponent()
        connecting = true
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.connecting = false
                guard result == .OK, let url = panel.url else { return }
                self.connect(provider, folder: url)
            }
        }
    }

    private func connect(_ provider: AgentProvider, folder: URL) {
        guard folder.startAccessingSecurityScopedResource() else {
            showError("Couldn’t access configuration", "Choose the agent configuration folder again.")
            return
        }
        var keepAccess = false
        defer { if !keepAccess { folder.stopAccessingSecurityScopedResource() } }
        do {
            let bookmark = try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            try changeHooks(provider, root: folder, enabled: true)
            UserDefaults.standard.set(bookmark, forKey: bookmarkKey(provider))
            folders[provider] = folder
            connected.insert(provider)
            keepAccess = true
        } catch {
            showError("Couldn’t connect \(provider.label)", error.localizedDescription)
        }
    }

    private func disconnect(_ provider: AgentProvider) {
        guard let folder = folders[provider] else { return }
        do {
            try changeHooks(provider, root: folder, enabled: false)
            folder.stopAccessingSecurityScopedResource()
            folders.removeValue(forKey: provider)
            UserDefaults.standard.removeObject(forKey: bookmarkKey(provider))
            connected.remove(provider)
            seen.remove(provider)
            if AgentActivityMonitor.shared.session?.provider == provider { AgentActivityMonitor.shared.reset() }
        } catch {
            showError("Couldn’t disconnect \(provider.label)", error.localizedDescription)
        }
    }

    private func changeHooks(_ provider: AgentProvider, root: URL, enabled: Bool) throws {
        let file = root.appendingPathComponent(configName(provider))
        let fm = FileManager.default
        let exists = fm.fileExists(atPath: file.path)
        if exists {
            // Don't edit a symlink that could point outside the explicitly selected directory.
            let attributes = try fm.attributesOfItem(atPath: file.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw CocoaError(.fileWriteNoPermission) }
        }
        let original = exists ? try Data(contentsOf: file) : nil
        guard let changed = try AgentHookSupport.configured(original, provider: provider, command: command(provider), enabled: enabled) else { return }
        if let original {
            let backup = root.appendingPathComponent(configName(provider) + ".boring-notch-backup-" + UUID().uuidString)
            try original.write(to: backup, options: .withoutOverwriting)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
            // Refuse a concurrent change rather than overwrite another program's settings.
            guard try Data(contentsOf: file) == original else { throw CocoaError(.fileWriteUnknown) }
        } else if fm.fileExists(atPath: file.path) {
            throw CocoaError(.fileWriteFileExists)
        }
        try changed.write(to: file, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    func codexTranscript(_ path: String) -> URL? {
        guard let root = folders[.codex] else { return nil }
        let sessions = root.appendingPathComponent("sessions").resolvingSymlinksInPath()
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard url.path.hasPrefix(sessions.path + "/"), url.pathExtension == "jsonl",
              url.lastPathComponent.hasPrefix("rollout-") else { return nil }
        return url
    }

    private func showError(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
