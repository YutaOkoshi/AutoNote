import Foundation

public struct RecorderSnapshot: Equatable, Sendable, Codable {
    public var state: RecorderState
    public var meetingID: MeetingID?
    public var startedAt: Date?
    public var deviceName: String?
    /// Expiry of the countdown or the grace period.
    public var deadline: Date?
    public var isManual: Bool
    public var language: Language
    public var banner: String?
    /// The microphone is muted in AutoNote for the recording in progress (its audio is dropped; system audio is
    /// recorded as usual). Always false outside a recording.
    public var micMuted: Bool

    public init(state: RecorderState, meetingID: MeetingID? = nil, startedAt: Date? = nil, deviceName: String? = nil,
                deadline: Date? = nil, isManual: Bool = false, language: Language, banner: String? = nil,
                micMuted: Bool = false) {
        self.state = state; self.meetingID = meetingID; self.startedAt = startedAt; self.deviceName = deviceName
        self.deadline = deadline; self.isManual = isManual; self.language = language; self.banner = banner
        self.micMuted = micMuted
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.decode(RecorderState.self, forKey: .state)
        meetingID = try c.decodeIfPresent(MeetingID.self, forKey: .meetingID)
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt)
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName)
        deadline = try c.decodeIfPresent(Date.self, forKey: .deadline)
        isManual = try c.decode(Bool.self, forKey: .isManual)
        language = try c.decode(Language.self, forKey: .language)
        banner = try c.decodeIfPresent(String.self, forKey: .banner)
        micMuted = try c.decodeIfPresent(Bool.self, forKey: .micMuted) ?? false   // absent before this field
    }

    /// Only the countdown can be cancelled; the grace period cannot (§5.9).
    public var canCancelCountdown: Bool { state == .countdown }

    public static func idle(language: Language) -> RecorderSnapshot { RecorderSnapshot(state: .idle, language: language) }

    /// `meetingID` needs an explicit key: the snake-case strategies map `meeting_id` to `meetingId`, not `meetingID`.
    private enum CodingKeys: String, CodingKey {
        case state, startedAt, deviceName, deadline, isManual, language, banner, micMuted
        case meetingID = "meetingId"
    }
}
