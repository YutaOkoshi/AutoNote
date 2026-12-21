import Foundation

public enum TranscriptKind: String, Sendable {
    case live, raw, final
}

public struct AppPaths: Sendable, Equatable {
    public let root: URL

    public init(root: URL) { self.root = root }

    /// `~/Library/Application Support/AutoNote`
    public static var standard: AppPaths {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(filePath: NSHomeDirectory()).appending(path: "Library/Application Support", directoryHint: .isDirectory)
        return AppPaths(root: support.appending(path: "AutoNote", directoryHint: .isDirectory))
    }

    /// Uses `AUTONOTE_DATA_DIR` when present and non-empty, else `standard`.
    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> AppPaths {
        if let dir = environment["AUTONOTE_DATA_DIR"], !dir.isEmpty {
            return AppPaths(root: URL(filePath: dir, directoryHint: .isDirectory))
        }
        return .standard
    }

    public var settingsFile: URL { root.appending(path: "settings.json") }
    public var automationsFile: URL { root.appending(path: "automations.json") }
    public var recordingsDirectory: URL { root.appending(path: "recordings", directoryHint: .isDirectory) }
    public var queueJobsDirectory: URL { root.appending(path: "queue/jobs", directoryHint: .isDirectory) }
    public var logsDirectory: URL { root.appending(path: "logs", directoryHint: .isDirectory) }
    public var logFile: URL { root.appending(path: "logs/autonote.log") }
    /// The recording path's log (`AudioLog`): calls into the audio system and device changes. At most two files of
    /// `DiagnosticsLogFile.defaultMaxBytes` each (`audio.log` and `audio.log.1`).
    public var audioLogFile: URL { root.appending(path: "logs/audio.log") }
    /// The zips 「診断データを集める」 makes (`DiagnosticsCollector`); the newest few are kept.
    public var diagnosticsDirectory: URL { root.appending(path: "diagnostics", directoryHint: .isDirectory) }
    public var portableMirrorDirectory: URL { root.appending(path: "portable-mirror", directoryHint: .isDirectory) }
    public var vaultStateDirectory: URL { root.appending(path: "vault-state", directoryHint: .isDirectory) }
    public var modelsDirectory: URL { root.appending(path: "models", directoryHint: .isDirectory) }
    /// What the person puts here suggests things while recording (`SuggestionPluginFolder`). AutoNote never makes it by
    /// itself: only 「フォルダを開く」 in the settings does.
    public var suggestionPluginsDirectory: URL { root.appending(path: "plugins/suggestions", directoryHint: .isDirectory) }
    /// One line per failed run of a suggestion plugin (`DiagnosticsLogFile`).
    public var suggestionsLogFile: URL { root.appending(path: "logs/suggestions.log") }
    public var socketFile: URL { root.appending(path: "autonote.sock") }
    /// The questions written before a recording starts (moved into the meeting's `questions.json` on start).
    public var pendingQuestionsFile: URL { root.appending(path: "pending-questions.json") }

    public func meetingDirectory(_ id: MeetingID) -> URL {
        recordingsDirectory.appending(path: id.rawValue, directoryHint: .isDirectory)
    }
    public func manifestFile(_ id: MeetingID) -> URL { meetingDirectory(id).appending(path: "manifest.json") }
    /// Exists once the list's 「完全な無音でした」 line of the meeting was put away (the meeting was opened, or ×). Its own
    /// file, so the manifest, which the recorder and the queue write, keeps only what was recorded.
    public func micSilenceSeenFile(_ id: MeetingID) -> URL { meetingDirectory(id).appending(path: "mic-silence-seen") }
    public func tracksDirectory(_ id: MeetingID) -> URL { meetingDirectory(id).appending(path: "tracks", directoryHint: .isDirectory) }
    public func transcriptsDirectory(_ id: MeetingID) -> URL {
        root.appending(path: "transcripts", directoryHint: .isDirectory).appending(path: id.rawValue, directoryHint: .isDirectory)
    }
    public func transcriptFile(_ id: MeetingID, _ kind: TranscriptKind) -> URL {
        transcriptsDirectory(id).appending(path: "\(kind.rawValue).json")
    }
    public func minutesFile(_ id: MeetingID) -> URL { transcriptsDirectory(id).appending(path: "minutes.json") }
    public func liveSummaryFile(_ id: MeetingID) -> URL { transcriptsDirectory(id).appending(path: "live-summary.json") }
    /// The person's questions for the meeting, next to `live-summary.json` (a separate file so neither write undoes the other).
    public func questionsFile(_ id: MeetingID) -> URL { transcriptsDirectory(id).appending(path: "questions.json") }
    /// What the suggestion plugins said during the meeting (`SuggestionList`).
    public func suggestionsFile(_ id: MeetingID) -> URL { transcriptsDirectory(id).appending(path: "suggestions.json") }
    /// What the plugin's last failed run in the meeting wrote.
    public func suggestionFailureDirectory(_ id: MeetingID, plugin: String) -> URL {
        transcriptsDirectory(id).appending(path: "suggestion-failures", directoryHint: .isDirectory)
            .appending(path: plugin, directoryHint: .isDirectory)
    }
    public func vaultStateFile(_ id: MeetingID) -> URL { vaultStateDirectory.appending(path: "\(id.rawValue).json") }

    public func createBaseDirectories() throws {
        for dir in [root, recordingsDirectory, queueJobsDirectory, logsDirectory,
                    portableMirrorDirectory, vaultStateDirectory, modelsDirectory,
                    root.appending(path: "transcripts", directoryHint: .isDirectory)] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
