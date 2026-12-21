import AppKit
import AutoNoteCore
import SwiftUI

/// 「提案の Plugin」 in the Automations tab: what the plugins folder holds, a switch per plugin, and why one cannot run.
struct SuggestionPluginsSection: View {
    let paths: AppPaths
    let settings: SettingsStore

    @State private var listing = SuggestionPluginListing()
    @State private var disabled: Set<String> = []
    @State private var switchesKnown = true
    @State private var message: String?

    private var folder: URL { paths.suggestionPluginsDirectory }

    var body: some View {
        Section {
            if let problem = listing.problem { problemText(problem) }
            if !switchesKnown, !listing.plugins.isEmpty { problemText(SuggestionSwitches.unreadable) }
            if listing.plugins.isEmpty { Text(SuggestionPresentation.noPlugins).foregroundStyle(.secondary) }
            ForEach(listing.plugins) { plugin in
                Toggle(isOn: Binding(get: { !disabled.contains(plugin.id) }, set: { set(plugin.id, on: $0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: plugin.name)
                        Text(SuggestionPresentation.timing(plugin)).font(.caption).foregroundStyle(.secondary)
                        if let problem = plugin.problem { problemText(problem) }
                        if let keys = SuggestionPresentation.unknownKeys(plugin) { problemText(keys) }
                    }
                }
            }
            if let others = SuggestionPresentation.others(listing.others) {
                Text(others).font(.caption).foregroundStyle(.secondary)
            }
            if let message { problemText(message) }
            HStack {
                Button(SuggestionPresentation.openFolder) { openFolder() }
                Button(SuggestionPresentation.showLog) {
                    NSWorkspace.shared.activateFileViewerSelecting([paths.suggestionsLogFile])
                }
                .disabled(!FileManager.default.fileExists(atPath: paths.suggestionsLogFile.path))
            }
        } header: {
            Text(SuggestionPresentation.settingsTitle)
        } footer: {
            Text(SuggestionPresentation.settingsNote).font(.caption).foregroundStyle(.secondary)
        }
        .task { await reload() }
        .onWindowBecameKey { Task { await reload() } }
    }

    private func problemText(_ text: String) -> some View {
        Text(verbatim: text).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
    }

    private func reload() async {
        listing = SuggestionPluginFolder(url: folder).load()
        switchesKnown = SuggestionSwitches.off(paths) != nil
        if let s = try? await settings.load() { disabled = Set(s.disabledSuggestionPlugins) }
    }

    /// The scheduler reads the settings again within two seconds, a recording in progress included.
    private func set(_ id: String, on: Bool) {
        Task {
            do {
                let new = try await settings.update { s in
                    s.disabledSuggestionPlugins.removeAll { $0 == id }
                    if !on { s.disabledSuggestionPlugins.append(id) }
                }
                disabled = Set(new.disabledSuggestionPlugins)
                switchesKnown = true
                message = nil
            } catch {
                message = SettingsSaving.message(error)
            }
        }
    }

    private func openFolder() {
        do {
            // Only this user may write to it, whatever the umask: a plugin runs whatever is put here.
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            NSWorkspace.shared.open(folder)
        } catch {
            message = "フォルダを作れません（\((error as NSError).localizedDescription)）"
        }
    }
}
