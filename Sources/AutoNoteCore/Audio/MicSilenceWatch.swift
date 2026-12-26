import Foundation

/// Decides when to tell the user, while recording, that their own voice has been missing for a while, whatever the
/// cause (a headset whose call connection is gone, a built-in microphone opened with the display off, a source that
/// hangs). `SilenceMonitor` judges the microphone once, over the first 15 s; a silence that begins later is seen here.
///
/// Silence: every sample the recording got is exactly 0 (as 16-bit values, so what a file would hold), or nothing
/// arrived. The faintest room noise is not silence: a quiet room heard by the built-in microphone is far from it. Some
/// headsets send zeros while their wearer says nothing; in real meetings never for long (see `noticeSeconds`).
/// A headset's mute button looks the same as a fault, so the notice says when to ignore it.
public struct MicSilenceWatch: Sendable {
    /// Counted in real recordings (longest run of all-zero seconds on the microphone): at most 63 s in the meetings
    /// whose microphone worked (the next: 32, 22 and 15 s), at least 299 s in the recordings that stayed silent. Two
    /// minutes is about twice the first and less than half of the second. It is also well after the last rebuild for
    /// zeros (35 s in, `MicrophoneRecoveryPolicy.maxZeroRebuilds`), so what is told did not heal by itself.
    public static let noticeSeconds: Double = 120

    private var lastTick = TimelineTime.zero
    private var silentSeconds = 0.0
    /// The silence under way was told.
    public private(set) var told = false
    /// Some sound arrived in this recording.
    public private(set) var heard = false
    /// The longest silence of this recording so far, counted as for the notice (paused time left out, starting over
    /// where nobody expects sound). Kept in `audio_health` (`TrackHealth.longestSilenceSeconds`): the meeting list
    /// judges by it after the stop, so it says the same as the notice did while recording.
    public private(set) var longestSeconds = 0.0

    public init() {}

    /// Returns true when `chunk` ends a silence that was told.
    public mutating func observe(_ chunk: AudioChunk) -> Bool {
        guard chunk.samples.contains(where: { $0 != 0 }) else { return false }
        let ended = told
        heard = true
        startOver()
        // The silence begins where the sound ends, not at the last look.
        lastTick = max(lastTick, TimelineTime(seconds: chunk.start.seconds + Double(chunk.samples.count) / AudioChunk.sampleRate))
        return ended
    }

    /// The seconds of silence when it is time to tell, once per silence. Paused time does not count.
    /// `expected` false: no sound is due, or another notice says why (the microphone is muted in AutoNote, its device
    /// is awaited, it failed); starts over.
    public mutating func tick(now: TimelineTime, paused: Bool, expected: Bool) -> Int? {
        let delta = max(0, now.seconds - lastTick.seconds)
        lastTick = now
        guard expected else { startOver(); return nil }
        guard !paused else { return nil }
        silentSeconds += delta
        longestSeconds = max(longestSeconds, silentSeconds)
        guard !told, silentSeconds >= Self.noticeSeconds else { return nil }
        told = true
        return Int(silentSeconds)
    }

    /// Forgets the silence so far: the two minutes begin anew.
    public mutating func startOver() {
        silentSeconds = 0
        told = false
    }
}
