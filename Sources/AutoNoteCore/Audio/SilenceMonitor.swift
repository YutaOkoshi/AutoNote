import Foundation

public struct SilenceWarning: Equatable, Sendable {
    public var track: Track
    public var message: String

    public init(track: Track, message: String) {
        self.track = track
        self.message = message
    }
}

/// Decides when to tell the user that the microphone is silent or that system audio is not arriving.
/// Only recorded (non-paused) time counts, and for the microphone only time in which it was not muted in AutoNote.
/// Each warning is returned once.
public struct SilenceMonitor: Sendable {
    public static let micWindowSeconds: Double = 15
    public static let systemWindowSeconds: Double = 60
    public static let nearSilencePeakDBFS: Double = -60
    public static let micMessage = "マイクが無音です。機材と許可を確認してください"
    public static let systemMessage = "システム音声が届いていません。システム音声の録音許可と、会議アプリの音が出ているかを確認してください"

    private var lastTick: TimelineTime
    private var micSeconds = 0.0
    private var systemSilentSeconds = 0.0
    private var micPeak = -Double.infinity
    private var micJudged = false
    private var systemWarned = false

    public init(start: TimelineTime) {
        self.lastTick = start
    }

    public mutating func observe(_ track: Track, chunk: AudioChunk) {
        switch track {
        case .mic:
            micPeak = max(micPeak, AudioLevel.peakDBFS(chunk.samples))
        case .system:
            if chunk.samples.contains(where: { $0 != 0 }) { systemSilentSeconds = 0 }
        }
    }

    /// The user was already told about system audio in more specific words (`RecordingEvent.audioNotArriving`): the
    /// general warning stays away for the rest of the recording.
    public mutating func systemAudioWasToldAbout() { systemWarned = true }

    /// The same for a track that failed (`RecordingEvent.sourceFailed`): one notice per cause.
    public mutating func wasToldAbout(_ track: Track) {
        switch track {
        case .mic: micJudged = true
        case .system: systemWarned = true
        }
    }

    /// `micMuted`: the microphone is muted in AutoNote, so its audio is dropped on purpose and its window does not run.
    public mutating func tick(now: TimelineTime, paused: Bool, micMuted: Bool = false) -> [SilenceWarning] {
        let delta = max(0, now.seconds - lastTick.seconds)
        lastTick = now
        if !paused {
            if !micMuted { micSeconds += delta }
            systemSilentSeconds += delta
        }
        var warnings: [SilenceWarning] = []
        if !micJudged, micSeconds >= Self.micWindowSeconds {
            micJudged = true
            if micPeak < Self.nearSilencePeakDBFS {
                warnings.append(SilenceWarning(track: .mic, message: Self.micMessage))
            }
        }
        if !systemWarned, systemSilentSeconds >= Self.systemWindowSeconds {
            systemWarned = true
            warnings.append(SilenceWarning(track: .system, message: Self.systemMessage))
        }
        return warnings
    }
}
