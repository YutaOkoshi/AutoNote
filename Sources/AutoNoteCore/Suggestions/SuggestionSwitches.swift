import Foundation

/// Which suggestion plugins are switched off. A plugin may be off because it sends the meeting somewhere, so a
/// settings file that cannot be read must not count as "all on", which is what the defaults would say.
public enum SuggestionSwitches {
    public static let name = "Plugin のスイッチ"
    public static let unreadable = "設定を読めず、どの Plugin を切ってあるか分からないため動かしません。設定 › Automations でスイッチを確かめ、1 回切り替えると直ります"

    /// nil: not known. The file cannot be read, or `SettingsStore` moved a broken one aside and no new one was saved
    /// since. Only reads; the file stays where it is.
    public static func off(_ paths: AppPaths) -> Set<String>? {
        let file = paths.settingsFile
        if let data = try? Data(contentsOf: file) {
            return (try? AutoNoteJSON.decoder().decode(Settings.self, from: data)).map { Set($0.disabledSuggestionPlugins) }
        }
        let folder = file.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        guard !FileManager.default.fileExists(atPath: file.path),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        return names.contains { $0.hasPrefix(SettingsStore.asidePrefix) } ? nil : []
    }
}
