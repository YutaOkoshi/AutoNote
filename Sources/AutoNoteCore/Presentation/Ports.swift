import Foundation

/// The one error type the UI and the CLI see from a port. `CommandRouter` maps it to the wire.
public enum AppCommandError: Error, Equatable, Sendable {
    case notRecording, alreadyRecording, notFound(String), invalid(String), failed(String)
}

public enum RecorderCommand: Sendable { case start, stop, pause, resume, bookmark, muteMicrophone }

/// Which recorder commands are allowed in which state (spec §5.4, §5.9). Ports check this before acting.
public enum RecorderCommandRules {
    public static func check(_ c: RecorderCommand, state: RecorderState) throws(AppCommandError) {
        switch c {
        case .start:
            // From the countdown a manual start discards the countdown (§5.9).
            if [.recording, .paused, .grace].contains(state) { throw .alreadyRecording }
        case .stop, .bookmark, .muteMicrophone:
            if [.idle, .countdown].contains(state) { throw .notRecording }
        case .pause:
            switch state {
            case .recording: return
            case .idle, .countdown: throw .notRecording
            case .paused: throw .invalid("すでに一時停止中です")
            case .grace: throw .invalid("機材が外れているあいだは一時停止できません")
            }
        case .resume:
            switch state {
            case .paused: return
            case .idle, .countdown: throw .notRecording
            case .recording, .grace: throw .invalid("一時停止中ではありません")
            }
        }
    }
}

public protocol RecorderPort: Sendable {
    func current() async -> RecorderSnapshot
    func snapshots() async -> AsyncStream<RecorderSnapshot>
    /// The meeting timeline position (`RecordingSession.elapsed()`); nil when not recording (ruling X25).
    func elapsed() async -> TimelineTime?
    /// The last second's peak per track (`RecordingSession.levels()`), read on the existing 1-second tick; `[]` when idle.
    func levels() async -> [TrackLevel]
    /// `origin` says where the command came from; the coordinator logs it with the transition.
    func start(language: Language?, origin: RecordingControlOrigin) async throws
    func stop(origin: RecordingControlOrigin) async throws
    func pause(origin: RecordingControlOrigin) async throws
    func resume(origin: RecordingControlOrigin) async throws
    func bookmark(note: String?) async throws -> Bookmark
    /// Mutes or unmutes the microphone of the recording in progress; system audio is recorded as usual. Setting the
    /// value it already has is not an error.
    func setMicrophoneMuted(_ muted: Bool, origin: RecordingControlOrigin) async throws
    func cancelCountdown(origin: RecordingControlOrigin) async
    func setLanguage(_ l: Language) async
    func handleNotice(_ action: UserNoticeAction, origin: RecordingControlOrigin) async
}

public protocol RecordingEventsPort: Sendable {
    func events() async -> AsyncStream<RecordingEvent>
}

public struct QueueStatus: Equatable, Sendable {
    /// Every job in the queue snapshot, including done jobs that carry a `summaryFailure` (ruling X15).
    public var items: [QueueItemDTO]
    public var pausedForRecording: Bool

    public init(items: [QueueItemDTO] = [], pausedForRecording: Bool = false) {
        self.items = items
        self.pausedForRecording = pausedForRecording
    }

    public static let empty = QueueStatus()

    /// A job is held back by the rate-limit round (`PostProcessingQueue.finish`): waiting with a `notBefore` and a
    /// `rate_limited` summary failure. Overwrite confirmations and ordinary retries do not count.
    public var isInRateLimitWait: Bool {
        items.contains { $0.state == JobState.waiting.rawValue && $0.notBefore != nil
            && $0.summaryFailure == SummaryFailureKind.rateLimited.rawValue }
    }
}

public protocol QueuePort: Sendable {
    func status() async -> QueueStatus
    func updates() async -> AsyncStream<QueueStatus>
    func retry(_ id: MeetingID) async throws
    func regenerate(_ id: MeetingID) async throws
    func resolveOverwrite(_ id: MeetingID, overwrite: Bool) async throws
    func acceptShortRecording(_ id: MeetingID) async throws
    func delete(_ id: MeetingID) async throws
}

public enum SaveMinutesOutcome: Equatable, Sendable {
    case saved(URL)
    /// The Vault file was edited outside AutoNote; nothing was saved (`minutes.json`, the manifest title and the
    /// Vault file are left alone) until the caller saves again with `overwrite: true`.
    case externallyEdited(URL)
}

public protocol MeetingsPort: Sendable {
    func rows() async throws -> [MeetingRow]
    func latestMinutesFile() async throws -> URL?
    func manifest(_ id: MeetingID) async throws -> Manifest
    func minutes(_ id: MeetingID) async throws -> MinutesOutput?
    func transcript(_ id: MeetingID, kind: TranscriptKind) async throws -> Transcript?
    func saveMinutes(_ id: MeetingID, _ m: MinutesOutput, renameFile: Bool, overwrite: Bool) async throws -> SaveMinutesOutcome
    func importAudio(_ file: URL, startedAt: Date?) async throws -> MeetingID
    /// Combines finished recordings of one meeting into a new meeting, queued from transcription; the sources get
    /// `merged_into` and leave the list and the Vault. Returns the new meeting's id.
    func merge(_ ids: [MeetingID]) async throws -> MeetingID
    func recover(_ id: MeetingID) async throws
    func discard(_ id: MeetingID) async throws
    /// Remembers across launches that the meeting's 「完全な無音でした」 line was put away (`MeetingRow.micSilentSeen`).
    func markMicSilenceSeen(_ id: MeetingID) async throws
    /// `transcripts/<id>/live-summary.json`; nil when the meeting has none.
    func liveSummary(_ id: MeetingID) async throws -> LiveSummaryState?
    /// `transcripts/<id>/suggestions.json`; empty when the meeting has none.
    func suggestions(_ id: MeetingID) async throws -> [Suggestion]
}

public protocol AutomationsPort: Sendable {
    func summaries() async -> ([AutomationSummary], warnings: [String])
    func run(name: String, meetingID: MeetingID) async throws -> AutomationRunRecord
    func recentRuns(limit: Int) async -> [AutomationRunRecord]
    func records() async -> AsyncStream<AutomationRunRecord>
}

/// Implemented by `LiveTranscriptionWiring`.
public protocol LiveTranscriptPort: Sendable {
    func updates() async -> AsyncStream<[Utterance]>
}

public enum LiveSummaryStatus: Equatable, Sendable { case active, pausedForRateLimit, failing }

/// One meeting's live summary as the card shows it; `state` is nil until the first result.
public struct LiveSummaryUpdate: Equatable, Sendable {
    public var meetingID: MeetingID
    public var state: LiveSummaryState?
    public var status: LiveSummaryStatus

    public init(meetingID: MeetingID, state: LiveSummaryState?, status: LiveSummaryStatus) {
        self.meetingID = meetingID
        self.state = state
        self.status = status
    }
}

/// Implemented by `LiveSummaryScheduler`.
public protocol LiveSummaryPort: Sendable {
    func updates() async -> AsyncStream<LiveSummaryUpdate>
}

/// Implemented by `SuggestionScheduler`.
public protocol SuggestionPort: Sendable {
    func updates() async -> AsyncStream<SuggestionUpdate>
}

/// No plugins: nothing is ever suggested.
public struct NoSuggestionPort: SuggestionPort {
    public init() {}
    public func updates() async -> AsyncStream<SuggestionUpdate> { AsyncStream { $0.finish() } }
}

/// Implemented by `LiveQuestionsRepository`: the person's questions, before and during a meeting.
public protocol LiveQuestionsPort: Sendable {
    func list(_ scope: LiveQuestionScope) async -> [LiveQuestion]
    /// Returns the list after the edit.
    @discardableResult func apply(_ edit: LiveQuestionEdit, to scope: LiveQuestionScope) async -> [LiveQuestion]
    /// Every change from now on (no replay).
    func updates() async -> AsyncStream<LiveQuestionsUpdate>
}

public protocol OutputFolderPort: Sendable {
    func isAvailable() async -> Bool
}

public protocol FileOpener: Sendable {
    func open(_ file: URL) async
}

public struct AppPorts: Sendable {
    public var recorder: any RecorderPort
    public var events: any RecordingEventsPort
    public var queue: any QueuePort
    public var meetings: any MeetingsPort
    public var automations: any AutomationsPort
    public var live: any LiveTranscriptPort
    public var outputFolder: any OutputFolderPort
    public var opener: any FileOpener
    public var readiness: any ReadinessPort
    public var liveSummary: any LiveSummaryPort
    public var questions: any LiveQuestionsPort
    public var translation: any TranslationPort
    public var update: any UpdatePort
    public var suggestions: any SuggestionPort

    public init(recorder: any RecorderPort, events: any RecordingEventsPort, queue: any QueuePort, meetings: any MeetingsPort,
                automations: any AutomationsPort, live: any LiveTranscriptPort, outputFolder: any OutputFolderPort,
                opener: any FileOpener, readiness: any ReadinessPort, liveSummary: any LiveSummaryPort,
                questions: any LiveQuestionsPort, translation: any TranslationPort = NoTranslationPort(),
                update: any UpdatePort = NoUpdatePort(), suggestions: any SuggestionPort = NoSuggestionPort()) {
        self.recorder = recorder
        self.events = events
        self.queue = queue
        self.meetings = meetings
        self.automations = automations
        self.live = live
        self.outputFolder = outputFolder
        self.opener = opener
        self.readiness = readiness
        self.liveSummary = liveSummary
        self.questions = questions
        self.translation = translation
        self.update = update
        self.suggestions = suggestions
    }
}
