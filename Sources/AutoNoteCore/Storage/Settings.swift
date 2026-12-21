import Foundation

public enum SummarizerKind: String, Codable, Sendable {
    case claudeCode = "claude_code"
}

public struct Shortcuts: Codable, Equatable, Sendable {
    public var bookmark: String
    public var toggleRecording: String
    public var togglePause: String
    /// Mutes / unmutes the microphone while recording. JSON `toggle_mic_mute`.
    public var toggleMicMute: String

    public init(bookmark: String = "ctrl+option+b", toggleRecording: String = "ctrl+option+r", togglePause: String = "ctrl+option+p",
                toggleMicMute: String = "ctrl+option+m") {
        self.bookmark = bookmark; self.toggleRecording = toggleRecording; self.togglePause = togglePause
        self.toggleMicMute = toggleMicMute
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Shortcuts()
        bookmark = try c.decodeIfPresent(String.self, forKey: .bookmark) ?? d.bookmark
        toggleRecording = try c.decodeIfPresent(String.self, forKey: .toggleRecording) ?? d.toggleRecording
        togglePause = try c.decodeIfPresent(String.self, forKey: .togglePause) ?? d.togglePause
        toggleMicMute = try c.decodeIfPresent(String.self, forKey: .toggleMicMute) ?? d.toggleMicMute
    }
}

public struct Settings: Codable, Equatable, Sendable {
    public var outputFolder: String? = nil
    public var claudePath: String? = nil
    /// Extra arguments put after AutoNote's own on every `claude` launch (minutes, live summary, login check).
    /// JSON `claude_args`.
    public var claudeArgs: [String] = []
    /// Environment variables for every `claude` launch, over the environment AutoNote builds (its PATH included).
    /// Names follow `isValidEnvironmentName`. JSON `claude_env`.
    public var claudeEnv: [String: String] = [:]
    public var claudeModel: String? = nil
    public var summarizerKind: SummarizerKind = .claudeCode
    public var launchAtLogin: Bool = true
    public var defaultLanguage: Language = .ja
    public var liveEngine: String? = nil
    public var liveModel: String? = nil
    public var finalEngine: String? = nil
    public var finalModel: String? = nil
    /// Threads for final (batch) whisper; nil = automatic (`MachineProfile.automaticBatchThreads`). Kept inside
    /// `MachineProfile.batchThreadRange`. JSON `final_threads`.
    public var finalThreads: Int? = nil { didSet { finalThreads = finalThreads.map(Self.clampThreads) } }
    public var voiceProcessing: Bool = false
    public var fillerRemoval: Bool = true
    public var countdownSeconds: Int = 5 { didSet { countdownSeconds = Self.clamp(countdownSeconds, 0, 30) } }
    public var disconnectGraceSeconds: Int = 30 { didSet { disconnectGraceSeconds = Self.clamp(disconnectGraceSeconds, 5, 300) } }
    public var startOnModelMatch: Bool = false
    public var audioRetentionDays: Int = 30
    public var shortcuts: Shortcuts = Shortcuts()
    /// True once the first launch has run (output folder default, main window opened). JSON `first_run_completed`.
    public var firstRunCompleted: Bool = false
    /// Live summary during recording (off by default: it sends confirmed live text to Claude Code). JSON `live_summary_enabled`.
    public var liveSummaryEnabled: Bool = false
    /// Seconds between live summary updates, kept inside `liveSummaryIntervalRange`. JSON `live_summary_interval_seconds`.
    public var liveSummaryIntervalSeconds: Int = 20 {
        didSet { liveSummaryIntervalSeconds = Self.clamp(liveSummaryIntervalSeconds, Self.liveSummaryIntervalRange.lowerBound, Self.liveSummaryIntervalRange.upperBound) }
    }
    /// Model for the live summary; never empty. JSON `live_summary_model`.
    public var liveSummaryModel: String = Settings.defaultLiveSummaryModel
    /// When to translate transcripts on this Mac (off by default). JSON `translation_mode`.
    public var translationMode: TranslationMode = .off
    /// What to translate into. JSON `translation_target`.
    public var translationTarget: TranslationTarget = .auto
    /// `0.8b` / `2b` / `8b`; nil = this Mac's default (`TranslationModelPolicy.defaultModel`). JSON `translation_model`.
    public var translationModel: String? = nil
    /// The PLaMo Community License revision the person accepted (`TranslationLicense.version`); nil = not accepted,
    /// and no translation model is downloaded or used. JSON `translation_license_version`.
    public var translationLicenseVersion: String? = nil
    /// Whether transcript lines show their translation under the original (the 「訳文」 switch, app-wide).
    /// JSON `translation_shown`.
    public var translationShown: Bool = true
    /// Check once a day for a new release and swap it in when nothing is going on (on by default).
    /// JSON `auto_update_enabled`.
    public var autoUpdateEnabled: Bool = true

    /// The items of the plugins folder that are switched off (`SuggestionPlugin.id`). JSON `disabled_suggestion_plugins`.
    public var disabledSuggestionPlugins: [String] = []

    public static let liveSummaryIntervalRange: ClosedRange<Int> = 10...120
    public static let defaultLiveSummaryModel = "haiku"

    public init() {}

    /// `^[A-Za-z_][A-Za-z0-9_]*$`: the names `claude_env` accepts.
    public static func isValidEnvironmentName(_ name: String) -> Bool {
        name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil
    }

    /// Keys logged by name only: their contents (variable names included) never reach the log.
    private static let opaqueKeys: Set<String> = ["claude_env"]

    /// The `settings.json` key names whose values differ between `old` and `new`, sorted; a nested object names the
    /// inner key (`shortcuts.toggle_recording`). For the log of a settings save, which never shows the values.
    public static func changedKeys(from old: Settings, to new: Settings) -> [String] {
        func object(_ s: Settings) -> [String: Any] {
            guard let data = try? AutoNoteJSON.encoder().encode(s),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
            return object
        }
        func diff(_ a: [String: Any], _ b: [String: Any], prefix: String) -> [String] {
            Set(a.keys).union(b.keys).flatMap { key -> [String] in
                let name = prefix + key
                switch (a[key], b[key]) {
                case (let x as [String: Any], let y as [String: Any]) where !opaqueKeys.contains(name):
                    return diff(x, y, prefix: name + ".")
                case (let x as NSObject, let y as NSObject): return x.isEqual(y) ? [] : [name]
                case (nil, nil): return []
                default: return [name]
                }
            }
        }
        return diff(object(old), object(new), prefix: "").sorted()
    }

    /// Read-only legacy key (`consent_notice_shown` after the snake-case conversion); never encoded.
    private enum LegacyKeys: String, CodingKey { case consentNoticeShown }

    private static func clamp(_ v: Int, _ lo: Int, _ hi: Int) -> Int { min(max(v, lo), hi) }
    private static func clampThreads(_ v: Int) -> Int {
        clamp(v, MachineProfile.batchThreadRange.lowerBound, MachineProfile.batchThreadRange.upperBound)
    }

    /// The value under `key`, or `fallback` when the key is missing or null. An unknown value (a newer or hand-edited
    /// file) also falls back instead of failing the whole file, and is reported under `name` (the JSON key).
    private static func known<T: RawRepresentable & CaseIterable, Key: CodingKey>(
        _ c: KeyedDecodingContainer<Key>, _ key: Key, _ name: String, default fallback: T,
        _ diagnostics: SettingsDiagnostics
    ) -> T where T.RawValue == String {
        guard c.contains(key), (try? c.decodeNil(forKey: key)) == false else { return fallback }
        let raw = try? c.decode(String.self, forKey: key)
        if let raw, let value = T(rawValue: raw) { return value }
        diagnostics.report(SettingsDiagnostics.ignoredValue(key: name, value: raw ?? "(not a string)",
                                                            known: T.allCases.map(\.rawValue), using: fallback.rawValue))
        return fallback
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let diagnostics = decoder.userInfo[SettingsDiagnostics.userInfoKey] as? SettingsDiagnostics ?? .shared
        outputFolder = try c.decodeIfPresent(String.self, forKey: .outputFolder)
        claudePath = try c.decodeIfPresent(String.self, forKey: .claudePath)
        claudeArgs = try c.decodeIfPresent([String].self, forKey: .claudeArgs) ?? []
        let env = try c.decodeIfPresent([String: String].self, forKey: .claudeEnv) ?? [:]
        claudeEnv = env.filter { Self.isValidEnvironmentName($0.key) }
        if claudeEnv.count < env.count {
            diagnostics.report(SettingsDiagnostics.droppedEnvironmentNames(env.count - claudeEnv.count))
        }
        claudeModel = try c.decodeIfPresent(String.self, forKey: .claudeModel)
        summarizerKind = try c.decodeIfPresent(SummarizerKind.self, forKey: .summarizerKind) ?? summarizerKind
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? launchAtLogin
        defaultLanguage = try c.decodeIfPresent(Language.self, forKey: .defaultLanguage) ?? defaultLanguage
        liveEngine = try c.decodeIfPresent(String.self, forKey: .liveEngine)
        liveModel = try c.decodeIfPresent(String.self, forKey: .liveModel)
        finalEngine = try c.decodeIfPresent(String.self, forKey: .finalEngine)
        finalModel = try c.decodeIfPresent(String.self, forKey: .finalModel)
        finalThreads = try c.decodeIfPresent(Int.self, forKey: .finalThreads).map(Self.clampThreads)
        voiceProcessing = try c.decodeIfPresent(Bool.self, forKey: .voiceProcessing) ?? voiceProcessing
        fillerRemoval = try c.decodeIfPresent(Bool.self, forKey: .fillerRemoval) ?? fillerRemoval
        countdownSeconds = Self.clamp(try c.decodeIfPresent(Int.self, forKey: .countdownSeconds) ?? countdownSeconds, 0, 30)
        disconnectGraceSeconds = Self.clamp(try c.decodeIfPresent(Int.self, forKey: .disconnectGraceSeconds) ?? disconnectGraceSeconds, 5, 300)
        startOnModelMatch = try c.decodeIfPresent(Bool.self, forKey: .startOnModelMatch) ?? startOnModelMatch
        audioRetentionDays = try c.decodeIfPresent(Int.self, forKey: .audioRetentionDays) ?? audioRetentionDays
        shortcuts = try c.decodeIfPresent(Shortcuts.self, forKey: .shortcuts) ?? shortcuts
        liveSummaryEnabled = try c.decodeIfPresent(Bool.self, forKey: .liveSummaryEnabled) ?? liveSummaryEnabled
        liveSummaryIntervalSeconds = Self.clamp(
            try c.decodeIfPresent(Int.self, forKey: .liveSummaryIntervalSeconds) ?? liveSummaryIntervalSeconds,
            Self.liveSummaryIntervalRange.lowerBound, Self.liveSummaryIntervalRange.upperBound)
        let model = (try c.decodeIfPresent(String.self, forKey: .liveSummaryModel) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        liveSummaryModel = model.isEmpty ? Self.defaultLiveSummaryModel : model
        translationMode = Self.known(c, .translationMode, "translation_mode", default: .off, diagnostics)
        translationTarget = Self.known(c, .translationTarget, "translation_target", default: .auto, diagnostics)
        translationModel = try c.decodeIfPresent(String.self, forKey: .translationModel)
        translationLicenseVersion = try c.decodeIfPresent(String.self, forKey: .translationLicenseVersion)
        translationShown = try c.decodeIfPresent(Bool.self, forKey: .translationShown) ?? translationShown
        autoUpdateEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoUpdateEnabled) ?? autoUpdateEnabled
        disabledSuggestionPlugins = try c.decodeIfPresent([String].self, forKey: .disabledSuggestionPlugins) ?? []
        // Backward compatibility: settings written while the consent notice existed carry `consent_notice_shown`.
        // Either key being true means the first run is done; only `first_run_completed` is written.
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        let legacyShown = try legacy.decodeIfPresent(Bool.self, forKey: .consentNoticeShown) ?? false
        firstRunCompleted = (try c.decodeIfPresent(Bool.self, forKey: .firstRunCompleted) ?? false) || legacyShown
    }
}
