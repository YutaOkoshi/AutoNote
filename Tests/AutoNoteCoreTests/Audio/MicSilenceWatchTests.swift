import Testing
import Foundation
@testable import AutoNoteCore
import AutoNoteTestSupport

private func t(_ s: Double) -> TimelineTime { TimelineTime(seconds: s) }

@Suite struct MicSilenceWatchTests {
    /// Zeros for `seconds` from `start`, with a tick after each second; returns when (and with how many seconds) it told.
    private func silence(_ w: inout MicSilenceWatch, from start: Int, seconds: Int, paused: Bool = false, expected: Bool = true) -> [Int] {
        (start..<(start + seconds)).compactMap { s in
            _ = w.observe(AudioFixtures.zeros(start: Double(s), seconds: 1))
            return w.tick(now: t(Double(s + 1)), paused: paused, expected: expected)
        }
    }

    /// The longest silence of a real meeting whose microphone worked (63 s) says nothing; the shortest one that was
    /// taken for a fault (299 s) is told, once.
    @Test func tellsAFaultButNotTheSilenceOfAnOrdinaryMeeting() {
        var ordinary = MicSilenceWatch()
        #expect(silence(&ordinary, from: 0, seconds: 63).isEmpty)
        #expect(ordinary.observe(AudioFixtures.tone(start: 63, seconds: 1)) == false)   // nothing to take back
        var fault = MicSilenceWatch()
        #expect(silence(&fault, from: 0, seconds: 299) == [120])
        #expect(fault.told)
    }

    @Test func noAudioAtAllCountsAsSilence() {
        var w = MicSilenceWatch()
        #expect(w.tick(now: t(119.9), paused: false, expected: true) == nil)
        #expect(w.tick(now: t(120), paused: false, expected: true) == 120)
        #expect(w.tick(now: t(500), paused: false, expected: true) == nil)
    }

    /// The faintest sample the recording can hold is sound: a quiet room is not a fault.
    @Test func oneNonZeroSampleStartsTheCountAgain() {
        var w = MicSilenceWatch()
        _ = silence(&w, from: 0, seconds: 119)
        var faint = AudioFixtures.zeros(start: 119, seconds: 1)
        faint.samples[faint.samples.count / 2] = -1
        #expect(!w.heard)
        #expect(w.observe(faint) == false)
        #expect(w.heard)
        #expect(w.tick(now: t(120), paused: false, expected: true) == nil)   // 1 s of silence
        #expect(silence(&w, from: 120, seconds: 118).isEmpty)
        #expect(silence(&w, from: 238, seconds: 5) == [120])
    }

    @Test func soundTakesItBackAndALaterSilenceIsToldAgain() {
        var w = MicSilenceWatch()
        #expect(silence(&w, from: 0, seconds: 130) == [120])
        #expect(w.observe(AudioFixtures.tone(start: 130, seconds: 1)) == true)
        #expect(!w.told)
        #expect(w.observe(AudioFixtures.tone(start: 131, seconds: 1)) == false)
        _ = w.tick(now: t(132), paused: false, expected: true)
        #expect(w.observe(AudioFixtures.tone(start: 132, seconds: 0.1)) == false)
        #expect(silence(&w, from: 132, seconds: 130) == [120])
    }

    /// The silence begins where the sound ended, also when the recording's clock ran long before the first look (a
    /// start that Core Audio held up for minutes).
    @Test func timeBeforeTheLastSoundDoesNotCount() {
        var w = MicSilenceWatch()
        #expect(w.observe(AudioFixtures.tone(start: 130, seconds: 1)) == false)
        #expect(w.tick(now: t(132), paused: false, expected: true) == nil)
        #expect(silence(&w, from: 132, seconds: 118).isEmpty)
        #expect(silence(&w, from: 250, seconds: 1) == [120])
    }

    /// A pause stands still; a microphone nobody expects sound from (muted in AutoNote, detached, failed) starts over.
    @Test func pausedTimeIsLeftOutAndUnexpectedSilenceStartsOver() {
        var w = MicSilenceWatch()
        #expect(silence(&w, from: 0, seconds: 100).isEmpty)
        #expect(silence(&w, from: 100, seconds: 600, paused: true).isEmpty)
        #expect(silence(&w, from: 700, seconds: 20) == [120])
        var away = MicSilenceWatch()
        #expect(silence(&away, from: 0, seconds: 100).isEmpty)
        #expect(silence(&away, from: 100, seconds: 600, expected: false).isEmpty)
        #expect(silence(&away, from: 700, seconds: 119).isEmpty)
        #expect(silence(&away, from: 819, seconds: 1) == [120])
    }

    /// What the meeting list judges by after the stop: the longest silence, counted as the notice counts it. Sound,
    /// a mute or a detached microphone end a silence; a pause neither ends nor lengthens it.
    @Test func keepsTheLongestSilenceCountedTheWayTheNoticeCountsIt() {
        var w = MicSilenceWatch()
        #expect(w.longestSeconds == 0)
        _ = silence(&w, from: 0, seconds: 22)
        _ = w.observe(AudioFixtures.tone(start: 22, seconds: 1)); _ = w.tick(now: t(23), paused: false, expected: true)
        _ = silence(&w, from: 23, seconds: 12)
        #expect(w.longestSeconds == 22)
        _ = w.observe(AudioFixtures.tone(start: 35, seconds: 1)); _ = w.tick(now: t(36), paused: false, expected: true)
        _ = silence(&w, from: 36, seconds: 100)
        _ = silence(&w, from: 136, seconds: 600, paused: true)
        _ = silence(&w, from: 736, seconds: 30)
        #expect(w.longestSeconds == 130)
        _ = silence(&w, from: 766, seconds: 600, expected: false)
        _ = silence(&w, from: 1366, seconds: 50)
        #expect(w.longestSeconds == 130)
        w.startOver()
        #expect(w.longestSeconds == 130)   // a silence that is over stays the longest
    }
}

/// The notice that one's own voice is missing, from the recording's events to what is shown.
@Suite struct RecordingSessionMicSilenceTests {
    /// A microphone that keeps counters, as the real ones do: the manifest's `audio_health` gets a microphone entry.
    private static func countedMic() -> FakeAudioSource { FakeAudioSource(track: .mic, health: SourceHealth()) }

    private func silent(_ h: SessionHarness, from start: Int, seconds: Int) async {
        for s in stride(from: start, to: start + seconds, by: 10) {
            await h.mic.emit(AudioFixtures.zeros(start: Double(s), seconds: 10))
            await h.system.emit(AudioFixtures.tone(start: Double(s), seconds: 10, track: .system))
            await h.session.waitUntilIdle()
            h.clock.advance(10); await h.session.tick()
        }
    }

    private func words(_ events: [RecordingEvent]) -> [String] {
        events.compactMap { e in
            switch e {
            case .audioNotArriving(.mic, let seconds, let heardBefore): "\(heardBefore ? "silent" : "neverHeard") \(seconds)"
            case .audioArrivingAgain(.mic): "again"
            case .silenceWarning(let w) where w.track == .mic: "15 s"
            case .microphoneMuted: "muted"
            case .microphoneUnmuted: "unmuted"
            case .microphoneDetached: "detached"
            case .microphoneAttached: "attached"
            case .sourceFailed(.mic, _): "failed"
            default: nil
            }
        }
    }

    /// Sound for a moment, then nothing for the rest of the meeting. The check at 15 s hears the moment.
    @Test func tellsASilenceThatBeginsAfterTheFirstMoment() async throws {
        let h = try await SessionHarness.make(mic: Self.countedMic()); _ = try await h.session.start(.init(language: .ja))
        let events = await h.session.events()
        await h.mic.emit(AudioFixtures.tone(start: 0, seconds: 10)); await h.session.waitUntilIdle()
        h.clock.advance(10); await h.session.tick()
        await silent(h, from: 10, seconds: 300)
        let m = try await h.session.stop()
        #expect(words(await eventsUntilStopped(events)) == ["silent 120"])
        // Not called a loss, nor marked: a muted headset looks the same (the row says how long it was silent).
        #expect(m.audioLoss == nil && !m.silenceWarning)
        // The row judges by the same count as the notice.
        #expect(m.audioHealth?.first { $0.track == .mic }?.longestSilenceSeconds == 300)
    }

    /// A headset that sends zeros between one's sentences: many short silences, a lot of them together, none long.
    /// Nothing is told, and the manifest keeps the longest, not the sum.
    @Test func shortSilencesOfAnOrdinaryMeetingAreNotAddedUp() async throws {
        let h = try await SessionHarness.make(mic: Self.countedMic()); _ = try await h.session.start(.init(language: .ja))
        let events = await h.session.events()
        for s in stride(from: 0, to: 600, by: 30) {
            await h.mic.emit(AudioFixtures.tone(start: Double(s), seconds: 10)); await h.session.waitUntilIdle()
            h.clock.advance(10); await h.session.tick()
            await silent(h, from: s + 10, seconds: 20)
        }
        let m = try await h.session.stop()
        #expect(words(await eventsUntilStopped(events)).isEmpty)
        let mic = try #require(m.audioHealth?.first { $0.track == .mic })
        #expect(mic.zeroSeconds == 400 && mic.longestSilenceSeconds == 20)
        #expect(m.audioHealth?.first { $0.track == .system }?.longestSilenceSeconds == nil)
        #expect(AudioLossPresentation.micSilentLabel(health: m.audioHealth, losses: m.audioLoss, recordedSeconds: m.duration) == nil)
    }

    @Test func saysWhenTheVoiceWasNeverHeardAndWhenItComesBack() async throws {
        let h = try await SessionHarness.make(); _ = try await h.session.start(.init(language: .ja))
        let events = await h.session.events()
        await silent(h, from: 0, seconds: 130)
        await h.mic.emit(AudioFixtures.tone(start: 130, seconds: 10)); await h.session.waitUntilIdle()
        h.clock.advance(10); await h.session.tick()
        await silent(h, from: 140, seconds: 130)
        _ = try await h.session.stop()
        #expect(words(await eventsUntilStopped(events)) == ["15 s", "neverHeard 120", "again", "silent 120"])
    }

    /// Nobody wants to hear that a microphone they muted is silent; after the unmute the two minutes begin anew, also
    /// for a silence that had been told before the mute.
    @Test func aMuteInAutoNoteTakesItBackAndStartsOver() async throws {
        let h = try await SessionHarness.make(mic: Self.countedMic()); _ = try await h.session.start(.init(language: .ja))
        let events = await h.session.events()
        await h.mic.emit(AudioFixtures.tone(start: 0, seconds: 10)); await h.session.waitUntilIdle()
        h.clock.advance(10); await h.session.tick()
        await silent(h, from: 10, seconds: 120)
        try await h.session.setMicrophoneMuted(true)
        await silent(h, from: 130, seconds: 600)
        try await h.session.setMicrophoneMuted(false)
        await silent(h, from: 730, seconds: 110)
        await silent(h, from: 840, seconds: 10)
        let m = try await h.session.stop()
        #expect(words(await eventsUntilStopped(events)) == ["silent 120", "muted", "unmuted", "silent 120"])
        // The muted ten minutes are not a silence of the microphone.
        #expect(m.audioHealth?.first { $0.track == .mic }?.longestSilenceSeconds == 120)
    }

    /// The mute took the notice back: a silence that goes on after a short mute is told again.
    @Test func aShortMuteDoesNotSilenceTheNoticeForGood() async throws {
        let h = try await SessionHarness.make(); _ = try await h.session.start(.init(language: .ja))
        let events = await h.session.events()
        await h.mic.emit(AudioFixtures.tone(start: 0, seconds: 10)); await h.session.waitUntilIdle()
        h.clock.advance(10); await h.session.tick()
        await silent(h, from: 10, seconds: 120)
        try await h.session.setMicrophoneMuted(true)
        try await h.session.setMicrophoneMuted(false)                           // no tick in between
        await silent(h, from: 130, seconds: 120)
        _ = try await h.session.stop()
        #expect(words(await eventsUntilStopped(events)) == ["silent 120", "muted", "unmuted", "silent 120"])
    }

    /// The headset came back but could not be opened, nor could the default input: the recording goes on without a
    /// microphone and no other notice says so.
    @Test func aMicrophoneThatDidNotComeBackIsTold() async throws {
        let h = try await SessionHarness.make(mic: Self.countedMic()); _ = try await h.session.start(.init(language: .ja))
        let events = await h.session.events()
        await h.mic.emit(AudioFixtures.tone(start: 0, seconds: 10)); await h.session.waitUntilIdle()
        h.clock.advance(10); await h.session.tick()
        try await h.session.detachMicrophone()
        for _ in 0..<20 { h.clock.advance(10); await h.session.tick() }      // waiting for the headset: its own notice
        for _ in 0..<2 {
            h.factory.nextMicrophone = FakeAudioSource(track: .mic, startError: FakeError(message: "boom"))
            await #expect(throws: FakeError.self) { try await h.session.attachMicrophone(deviceUID: nil) }
        }
        for _ in 0..<30 { h.clock.advance(10); await h.session.tick() }
        let m = try await h.session.stop()
        #expect(words(await eventsUntilStopped(events)) == ["detached", "silent 120"])
        // The time without a microphone after it could not be opened again counts as silence for the row too, as for
        // the notice; the wait for the headset before that does not.
        #expect(m.audioHealth?.first { $0.track == .mic }?.longestSilenceSeconds == 300)
        #expect(AudioLossPresentation.micSilentLabel(health: m.audioHealth, losses: m.audioLoss, recordedSeconds: m.duration)
                == "マイクが約 5 分続けて完全な無音でした（ミュートしていたなら問題ありません）")
    }

    /// The notice goes with the headset (`NoticeRelay`); one that comes back silent is told again.
    @Test func aHeadsetThatComesBackSilentIsToldAgain() async throws {
        let h = try await SessionHarness.make(); _ = try await h.session.start(.init(language: .ja))
        let events = await h.session.events()
        await h.mic.emit(AudioFixtures.tone(start: 0, seconds: 10)); await h.session.waitUntilIdle()
        h.clock.advance(10); await h.session.tick()
        await silent(h, from: 10, seconds: 120)
        try await h.session.detachMicrophone()
        h.factory.nextMicrophone = FakeAudioSource(track: .mic)
        try await h.session.attachMicrophone(deviceUID: nil)                    // no tick in between
        for _ in 0..<12 { h.clock.advance(10); await h.session.tick() }
        _ = try await h.session.stop()
        #expect(words(await eventsUntilStopped(events)) == ["silent 120", "detached", "attached", "silent 120"])
    }

    /// Paused to fix the headset: the notice goes when the sound is back, before the resume.
    @Test func soundDuringAPauseTakesTheNoticeBack() async throws {
        let h = try await SessionHarness.make(); _ = try await h.session.start(.init(language: .ja))
        let events = await h.session.events()
        await h.mic.emit(AudioFixtures.tone(start: 0, seconds: 10)); await h.session.waitUntilIdle()
        h.clock.advance(10); await h.session.tick()
        await silent(h, from: 10, seconds: 120)
        try await h.session.pause()
        await h.mic.emit(AudioFixtures.tone(start: 130, seconds: 1, value: 2000)); await h.session.waitUntilIdle()
        #expect(await !h.session.micSilence.told)
        h.clock.advance(1)
        let m = try await h.session.stop()
        #expect(words(await eventsUntilStopped(events)) == ["silent 120", "again"])
        #expect(try !h.samples(m, .mic).contains(2000))                         // heard, not recorded
    }

    /// An automatic recording usually ends with the headset away; the next one has its microphone.
    @Test func aRecordingThatEndedWithoutItsHeadsetDoesNotSilenceTheNext() async throws {
        let h = try await SessionHarness.make(); _ = try await h.session.start(.init(language: .ja))
        try await h.session.detachMicrophone()
        _ = try await h.session.stop()
        _ = try await h.session.start(.init(language: .ja))
        let events = await h.session.events()
        await silent(h, from: 0, seconds: 120)
        _ = try await h.session.stop()
        #expect(words(await eventsUntilStopped(events)) == ["15 s", "neverHeard 120"])
    }

    /// The session is used again and again: a recording that ended silent does not keep the next one from being told.
    @Test func theNextRecordingStartsAfresh() async throws {
        let h = try await SessionHarness.make()
        for _ in 0..<2 {
            _ = try await h.session.start(.init(language: .ja))
            let events = await h.session.events()
            await silent(h, from: 0, seconds: 120)
            _ = try await h.session.stop()
            #expect(words(await eventsUntilStopped(events)) == ["15 s", "neverHeard 120"])
        }
    }

    /// A microphone that could not be opened has its own notice: nothing more is said about its silence.
    @Test func aMicrophoneThatFailedAtTheStartIsNotCalledSilent() async throws {
        let h = try await SessionHarness.make(mic: FakeAudioSource(track: .mic, startError: FakeError(message: "boom")))
        let events = await h.session.events()
        _ = try await h.session.start(.init(language: .ja))
        for _ in 0..<30 { h.clock.advance(10); await h.session.tick() }
        _ = try await h.session.stop()
        #expect(words(await eventsUntilStopped(events)) == ["failed"])
    }

    @Test func pausedTimeDoesNotCount() async throws {
        let h = try await SessionHarness.make(mic: Self.countedMic()); _ = try await h.session.start(.init(language: .ja))
        let events = await h.session.events()
        await h.mic.emit(AudioFixtures.tone(start: 0, seconds: 10)); await h.session.waitUntilIdle()
        h.clock.advance(10); await h.session.tick()
        await silent(h, from: 10, seconds: 100)
        try await h.session.pause()
        await silent(h, from: 110, seconds: 600)
        try await h.session.resume()
        await silent(h, from: 710, seconds: 10)
        #expect(await !h.session.micSilence.told)
        await silent(h, from: 720, seconds: 10)
        let m = try await h.session.stop()
        #expect(words(await eventsUntilStopped(events)) == ["silent 120"])
        #expect(m.audioHealth?.first { $0.track == .mic }?.longestSilenceSeconds == 120)
    }

    /// A headset that went away has its own notice; a failed microphone too.
    @Test func aDetachedOrFailedMicrophoneIsNotCalledSilent() async throws {
        let h = try await SessionHarness.make(); _ = try await h.session.start(.init(language: .ja))
        let events = await h.session.events()
        await h.mic.emit(AudioFixtures.tone(start: 0, seconds: 10)); await h.session.waitUntilIdle()
        h.clock.advance(10); await h.session.tick()
        try await h.session.detachMicrophone()
        for _ in 0..<30 { h.clock.advance(10); await h.session.tick() }
        let next = FakeAudioSource(track: .mic)
        h.factory.nextMicrophone = next
        try await h.session.attachMicrophone(deviceUID: nil)
        for _ in 0..<12 { h.clock.advance(10); await h.session.tick() }      // attached and silent: told after 2 minutes
        await h.session.reportWriterFailures([(.mic, FakeError(message: "boom"))])
        for _ in 0..<30 { h.clock.advance(10); await h.session.tick() }
        _ = try await h.session.stop()
        #expect(words(await eventsUntilStopped(events)) == ["detached", "attached", "silent 120", "failed"])
    }
}
