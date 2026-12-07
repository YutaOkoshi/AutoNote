import Foundation

public struct DeviceRef: Codable, Equatable, Hashable, Sendable {
    public var name: String
    public var uid: String
    public var transport: String

    public init(name: String, uid: String, transport: String) {
        self.name = name; self.uid = uid; self.transport = transport
    }
}

public struct Manifest: Codable, Equatable, Hashable, Sendable {
    public var id: MeetingID
    public var title: String?
    public var startedAt: Date
    public var endedAt: Date?
    public var source: MeetingSource
    public var device: DeviceRef?
    public var language: Language
    public var tracks: [TrackFile]
    public var pauses: [PauseInterval]
    /// The stretches in which the person had muted the microphone in AutoNote (`RecordingSession.setMicrophoneMuted`):
    /// the microphone track is silent there on purpose, system audio is recorded as usual. An open one runs to the
    /// end of the recording. nil when the microphone was never muted (and on recordings made before this field).
    public var micMutes: [PauseInterval]?
    public var bookmarks: [Bookmark]
    public var status: MeetingStatus
    public var silenceWarning: Bool
    public var autonoteVersion: String
    /// The meeting note last written to the Vault: its absolute path and title (nil when it had no title). The list
    /// falls back to these when the current output folder does not hold the note, so changing the output folder
    /// leaves the finished meeting's title and 「Finder で表示」 alone (the note stays in the old folder).
    public var notePath: String?
    public var noteTitle: String?
    /// Set on a meeting made by `autonote merge`: the meetings it was combined from, oldest first.
    public var mergedFrom: [MeetingID]?
    /// Set on a meeting that was combined into another one: the combined meeting. Such a meeting is kept on disk
    /// (its recordings follow the retention rules) but left out of the list and the Vault. Removing this key and
    /// deleting the combined meeting undoes a merge.
    public var mergedInto: MeetingID?
    /// Live recordings since this field was added: per track, the seconds without callbacks, the seconds of all-zero
    /// samples and the input rebuilds (`SourceHealth`). nil on older and imported meetings.
    public var audioHealth: [TrackHealth]?
    /// The tracks that are missing part of their audio, judged from `audioHealth` and the source failures at the stop
    /// (`AudioLossRule`). nil when no track is, and on older and imported meetings.
    public var audioLoss: [TrackLoss]?

    public init(id: MeetingID, title: String?, startedAt: Date, endedAt: Date?, source: MeetingSource,
                device: DeviceRef?, language: Language, tracks: [TrackFile], pauses: [PauseInterval],
                bookmarks: [Bookmark], status: MeetingStatus, silenceWarning: Bool, autonoteVersion: String,
                notePath: String? = nil, noteTitle: String? = nil,
                mergedFrom: [MeetingID]? = nil, mergedInto: MeetingID? = nil, audioHealth: [TrackHealth]? = nil,
                audioLoss: [TrackLoss]? = nil, micMutes: [PauseInterval]? = nil) {
        self.id = id; self.title = title; self.startedAt = startedAt; self.endedAt = endedAt
        self.source = source; self.device = device; self.language = language
        self.tracks = tracks; self.pauses = pauses; self.bookmarks = bookmarks
        self.status = status; self.silenceWarning = silenceWarning; self.autonoteVersion = autonoteVersion
        self.notePath = notePath; self.noteTitle = noteTitle
        self.mergedFrom = mergedFrom; self.mergedInto = mergedInto
        self.audioHealth = audioHealth; self.audioLoss = audioLoss
        self.micMutes = micMutes
    }

    /// `endedAt - startedAt` in seconds; nil while still recording.
    public var duration: Double? { endedAt.map { $0.timeIntervalSince(startedAt) } }
}
