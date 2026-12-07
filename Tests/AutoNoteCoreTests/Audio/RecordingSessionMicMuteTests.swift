import Testing
import Foundation
import Synchronization
@testable import AutoNoteCore
import AutoNoteTestSupport

private func t(_ s: Double) -> TimelineTime { TimelineTime(seconds: s) }

/// Muting the microphone in AutoNote while recording: its audio is dropped, system audio is recorded as usual,
/// and nothing afterwards says the recording went wrong.
@Suite struct RecordingSessionMicMuteTests {
    @Test func muteDropsOnlyTheMicrophoneAndRecordsTheInterval() async throws {
        let h = try await SessionHarness.make(); let id = try await h.session.start(.init(language: .ja))
        let events = await h.session.events()
        await h.mic.emit(AudioFixtures.tone(start: 0, seconds: 10))
        await h.system.emit(AudioFixtures.tone(start: 0, seconds: 10, track: .system))
        h.clock.advance(10); try await h.session.setMicrophoneMuted(true)
        #expect(await h.session.microphoneMuted)
        #expect(await h.session.state == .recording(id))                       // not a pause
        #expect(try await h.manifests.load(id).micMutes == [PauseInterval(start: t(10))])
        await h.mic.emit(AudioFixtures.tone(start: 10, seconds: 10, value: 2000))
        await h.system.emit(AudioFixtures.tone(start: 10, seconds: 10, value: 3000, track: .system))
        await h.session.waitUntilIdle()
        h.clock.advance(10); try await h.session.setMicrophoneMuted(false)
        #expect(await !h.session.microphoneMuted)
        await h.mic.emit(AudioFixtures.tone(start: 20, seconds: 5))
        await h.system.emit(AudioFixtures.tone(start: 20, seconds: 5, track: .system))
        h.clock.advance(5); let m = try await h.session.stop()

        #expect(m.micMutes == [PauseInterval(start: t(10), end: t(20))])
        #expect(m.pauses.isEmpty)
        // The microphone track keeps its length: the muted stretch is silence, what was said in it is not there.
        let mic = try h.samples(m, .mic)
        #expect(abs(try h.duration(m, .mic) - 25) < 0.05)
        #expect(!mic.contains(2000))
        let rate = Int(AudioChunk.sampleRate)
        #expect(mic[(10 * rate)..<(20 * rate)].allSatisfy { $0 == 0 })
        #expect(mic[(9 * rate)..<(10 * rate)].allSatisfy { $0 == 1000 } && mic[(20 * rate)..<(21 * rate)].allSatisfy { $0 == 1000 })
        // System audio went on through the mute.
        let system = try h.samples(m, .system)
        #expect(system[(10 * rate)..<(20 * rate)].allSatisfy { $0 == 3000 })
        #expect(abs(try h.duration(m, .system) - 25) < 0.05)
        // Nothing says the recording failed.
        #expect(m.silenceWarning == false && m.audioLoss == nil && m.status != .recording)
        let received = await eventsUntilStopped(events)
        #expect(received.filter { if case .microphoneMuted = $0 { true } else if case .microphoneUnmuted = $0 { true } else { false } }
                == [.microphoneMuted(t(10)), .microphoneUnmuted(t(20))])
        #expect(!received.contains { if case .silenceWarning = $0 { true } else if case .sourceFailed = $0 { true } else { false } })
    }

    /// The cut is by where a chunk starts on the timeline, not by when it is handled: what is captured after the
    /// mute is dropped even if it is handled before the mute took effect, and the other way round at the unmute.
    @Test func theCutFollowsTheTimelineNotTheOrderOfHandling() async throws {
        let h = try await SessionHarness.make(); _ = try await h.session.start(.init(language: .ja))
        h.clock.advance(10); try await h.session.setMicrophoneMuted(true)        // muted from 10 s
        await h.mic.emit(AudioFixtures.tone(start: 8, seconds: 1))               // late, from before the mute: kept
        await h.mic.emit(AudioFixtures.tone(start: 10, seconds: 1, value: 2000))
        h.clock.advance(10); try await h.session.setMicrophoneMuted(false)       // unmuted from 20 s
        await h.mic.emit(AudioFixtures.tone(start: 19, seconds: 1, value: 2000)) // late, from before the unmute: dropped
        await h.mic.emit(AudioFixtures.tone(start: 20, seconds: 1, value: 3000))
        h.clock.advance(5); let m = try await h.session.stop()
        let mic = try h.samples(m, .mic), rate = Int(AudioChunk.sampleRate)
        #expect(!mic.contains(2000))
        #expect(mic[(8 * rate)..<(9 * rate)].allSatisfy { $0 == 1000 } && mic[(20 * rate)..<(21 * rate)].allSatisfy { $0 == 3000 })
        #expect(mic[(9 * rate)..<(20 * rate)].allSatisfy { $0 == 0 })
    }

    /// What was captured while muted must not be written after the unmute either, even when it is still queued.
    @Test func whatArrivedWhileMutedIsDroppedEvenWhenTheUnmuteComesRightAfter() async throws {
        let h = try await SessionHarness.make(); _ = try await h.session.start(.init(language: .ja))
        try await h.session.setMicrophoneMuted(true)
        await h.mic.emit(AudioFixtures.tone(start: 0, seconds: 3, value: 2000))   // not waited for
        h.clock.advance(3); try await h.session.setMicrophoneMuted(false)
        await h.mic.emit(AudioFixtures.tone(start: 3, seconds: 2))
        h.clock.advance(2); let m = try await h.session.stop()
        let mic = try h.samples(m, .mic)
        #expect(!mic.contains(2000) && mic.contains(1000))
    }

    @Test func aMutedMicrophoneIsNotFedToLiveTranscriptionButSystemAudioIs() async throws {
        let h = try await SessionHarness.make(); _ = try await h.session.start(.init(language: .ja))
        let micStream = await h.session.audio(for: .mic), systemStream = await h.session.audio(for: .system)
        try await h.session.setMicrophoneMuted(true)
        await h.mic.emit(AudioFixtures.tone(start: 0, seconds: 1, value: 2000))
        await h.system.emit(AudioFixtures.tone(start: 0, seconds: 1, value: 3000, track: .system))
        await h.session.waitUntilIdle()
        #expect(await h.session.levels().first { $0.track == .mic }?.peakDBFS == -.infinity)
        try await h.session.setMicrophoneMuted(false)
        await h.mic.emit(AudioFixtures.tone(start: 1, seconds: 1))
        h.clock.advance(2); _ = try await h.session.stop()
        var mic: [Int16] = [], system: [Int16] = []
        for await chunk in micStream { mic += chunk.samples }
        for await chunk in systemStream { system += chunk.samples }
        #expect(!mic.contains(2000) && mic.contains(1000))
        #expect(system.contains(3000))
    }

    /// 15 s without a sound from the microphone is a warning, unless the microphone was muted for them.
    @Test func noSilenceWarningForAMutedMicrophone() async throws {
        let h = try await SessionHarness.make(); let id = try await h.session.start(.init(language: .ja))
        let events = await h.session.events()
        try await h.session.setMicrophoneMuted(true)
        for _ in 0..<4 { h.clock.advance(10); await h.session.tick() }           // 40 s muted, no microphone audio
        #expect(try await h.manifests.load(id).silenceWarning == false)
        // Unmuted and speaking: the window runs on the unmuted time, and what it hears is sound.
        try await h.session.setMicrophoneMuted(false)
        await h.mic.emit(AudioFixtures.tone(start: 40, seconds: 15))
        await h.session.waitUntilIdle()
        h.clock.advance(15); await h.session.tick()
        let m = try await h.session.stop()
        #expect(m.silenceWarning == false)
        let received = await eventsUntilStopped(events)
        #expect(!received.contains { if case .silenceWarning = $0 { true } else { false } })
    }

    /// The same warning still comes for a microphone that is on and silent after an earlier mute.
    @Test func theSilenceWindowRunsAgainAfterTheUnmute() async throws {
        let h = try await SessionHarness.make(); _ = try await h.session.start(.init(language: .ja))
        let events = await h.session.events()
        try await h.session.setMicrophoneMuted(true)
        h.clock.advance(20); await h.session.tick()
        try await h.session.setMicrophoneMuted(false)
        h.clock.advance(14); await h.session.tick()
        h.clock.advance(1); await h.session.tick()                               // 15 s unmuted, still nothing
        _ = try await h.session.stop()
        let warned = await eventsUntilStopped(events).compactMap { e -> Track? in
            if case .silenceWarning(let w) = e { w.track } else { nil }
        }
        #expect(warned == [.mic])
    }

    @Test func muteHoldsThroughAPauseAndAnOpenMuteEndsAtTheStop() async throws {
        let h = try await SessionHarness.make(); _ = try await h.session.start(.init(language: .ja))
        h.clock.advance(5); try await h.session.pause()
        h.clock.advance(5); try await h.session.setMicrophoneMuted(true)         // while paused
        h.clock.advance(5); try await h.session.resume()
        #expect(await h.session.microphoneMuted)
        await h.mic.emit(AudioFixtures.tone(start: 15, seconds: 5, value: 2000))
        await h.system.emit(AudioFixtures.tone(start: 15, seconds: 5, value: 3000, track: .system))
        h.clock.advance(5); let m = try await h.session.stop()
        #expect(m.micMutes == [PauseInterval(start: t(10), end: t(20))])
        #expect(m.pauses == [PauseInterval(start: t(5), end: t(15))])
        #expect(try !h.samples(m, .mic).contains(2000))
        #expect(try h.samples(m, .system).contains(3000))
    }

    @Test func settingTheSameValueAgainDoesNothingAndEveryRecordingStartsUnmuted() async throws {
        let h = try await SessionHarness.make()
        await #expect(throws: RecordingError.notRecording) { try await h.session.setMicrophoneMuted(true) }
        _ = try await h.session.start(.init(language: .ja))
        let events = await h.session.events()
        try await h.session.setMicrophoneMuted(false)                            // already unmuted
        h.clock.advance(2); try await h.session.setMicrophoneMuted(true)
        h.clock.advance(2); try await h.session.setMicrophoneMuted(true)         // already muted
        h.clock.advance(2); let m = try await h.session.stop()
        #expect(m.micMutes == [PauseInterval(start: t(2), end: t(6))])
        let received = await eventsUntilStopped(events)
        #expect(received.filter { if case .microphoneMuted = $0 { true } else { false } }.count == 1)
        #expect(await !h.session.microphoneMuted)

        let second = try await h.session.start(.init(language: .ja))
        #expect(await !h.session.microphoneMuted)
        await h.mic.emit(AudioFixtures.tone(start: 0, seconds: 1, value: 2000))
        h.clock.advance(1); let m2 = try await h.session.stop()
        #expect(m2.id == second && m2.micMutes == nil)
        #expect(try h.samples(m2, .mic).contains(2000))
    }
}

@Suite struct MicMuteRecordsTests {
    @Test func theSilenceMonitorDoesNotCountMutedTimeForTheMicrophone() {
        var monitor = SilenceMonitor(start: .zero)
        #expect(monitor.tick(now: t(30), paused: false, micMuted: true).isEmpty)
        #expect(monitor.tick(now: t(44), paused: false, micMuted: false).isEmpty)
        #expect(monitor.tick(now: t(45), paused: false, micMuted: false).map(\.track) == [.mic])
        // System audio's window runs whatever the microphone does: 60 s of recorded time without a sample.
        var system = SilenceMonitor(start: .zero)
        system.wasToldAbout(.mic)
        #expect(system.tick(now: t(59), paused: false, micMuted: true).isEmpty)
        #expect(system.tick(now: t(60), paused: false, micMuted: true).map(\.track) == [.system])
    }

    @Test func theManifestKeepsTheMutedStretchesAndOlderManifestsHaveNone() throws {
        var m = Samples.manifest
        m.micMutes = [PauseInterval(start: t(10), end: t(20)), PauseInterval(start: t(40))]
        let data = try AutoNoteJSON.encoder().encode(m)
        #expect(String(decoding: data, as: UTF8.self).contains("\"mic_mutes\""))
        #expect(try AutoNoteJSON.decoder().decode(Manifest.self, from: data) == m)
        let old = try AutoNoteJSON.encoder().encode(Samples.manifest)
        #expect(!String(decoding: old, as: UTF8.self).contains("mic_mutes"))
        #expect(try AutoNoteJSON.decoder().decode(Manifest.self, from: old).micMutes == nil)
    }

    @Test func crashRecoveryClosesAMuteLeftOpen() async throws {
        let paths = AppPaths(root: try TemporaryDirectory.make())
        let store = ManifestStore(paths: paths)
        var m = Samples.manifest
        m.id = MeetingID.make(start: Samples.start, timeZone: Samples.tokyo, suffix: "abcd")
        m.status = .recording; m.endedAt = nil; m.pauses = []
        m.micMutes = [PauseInterval(start: t(10), end: t(20)), PauseInterval(start: t(30))]
        var w = WAVSegmentWriter(track: .system, meetingDirectory: paths.meetingDirectory(m.id))
        _ = try w.open(at: .zero); _ = try w.write(AudioFixtures.tone(start: 0, seconds: 80, track: .system))
        _ = try w.close(at: t(80))
        m.tracks = [TrackFile(track: .system, relativePath: "tracks/system-000.wav", startOffset: .zero)]
        try await store.save(m)
        let r = try await CrashRecovery(paths: paths, manifests: store).recover(m.id)
        #expect(r.micMutes == [PauseInterval(start: t(10), end: t(20)), PauseInterval(start: t(30), end: t(80))])
    }

    @Test func aCombinedMeetingCarriesTheMutedStretchesOnItsOwnTimeline() throws {
        func recording(_ n: Int, start: Double, seconds: Double) -> Manifest {
            var m = Samples.manifest
            m.id = MeetingID.make(start: Samples.start.addingTimeInterval(start), timeZone: Samples.tokyo, suffix: String(format: "%04d", n))
            m.startedAt = Samples.start.addingTimeInterval(start); m.endedAt = m.startedAt.addingTimeInterval(seconds)
            m.source = .live; m.status = .transcriptOnly; m.pauses = []; m.bookmarks = []
            m.tracks = [TrackFile(track: .mic, relativePath: "tracks/mic-000.wav", startOffset: .zero, durationSeconds: seconds)]
            return m
        }
        var first = recording(1, start: 0, seconds: 100)
        first.micMutes = [PauseInterval(start: t(10), end: t(20))]
        var second = recording(2, start: 200, seconds: 100)
        second.micMutes = [PauseInterval(start: t(90))]                          // muted until the stop
        let plan = try MeetingCombiner.plan([second, first], newID: MeetingID(rawValue: "20261024-1400-ffff"), appVersion: "test")
        #expect(plan.manifest.micMutes == [PauseInterval(start: t(10), end: t(20)), PauseInterval(start: t(290), end: t(300))])
        let none = try MeetingCombiner.plan([recording(3, start: 0, seconds: 100), recording(4, start: 200, seconds: 100)],
                                            newID: MeetingID(rawValue: "20261024-1400-eeee"), appVersion: "test")
        #expect(none.manifest.micMutes == nil)
    }

    /// The note's transcript says where the microphone was muted, like a pause.
    @Test func theTranscriptMarksTheMutedStretches() {
        func u(_ s: Double, _ speaker: Speaker, _ text: String) -> Utterance {
            Utterance(start: t(s), end: t(s + 1), speaker: speaker, text: text, isFinal: true)
        }
        let us = [u(5, .me, "a"), u(100, .other, "b"), u(200, .me, "c")]
        #expect(TranscriptMarkdown.render(us, pauses: [PauseInterval(start: t(150), end: t(170))],
                                          micMutes: [PauseInterval(start: t(60), end: t(150)), PauseInterval(start: t(150), end: t(180))])
                == "**[00:00:05] 自分**: a ^t00-00-05\n\n── マイクをミュート 00:01:00〜00:02:30 ──\n\n**[00:01:40] 相手**: b ^t00-01-40\n\n"
                + "── 一時停止 00:02:30〜00:02:50 ──\n\n── マイクをミュート 00:02:30〜00:03:00 ──\n\n**[00:03:20] 自分**: c ^t00-03-20\n")
        // Muted to the end: the line comes after the last utterance. Without mutes nothing changes.
        #expect(TranscriptMarkdown.render([u(5, .other, "a")], pauses: [], micMutes: [PauseInterval(start: t(30), end: t(90))])
                == "**[00:00:05] 相手**: a ^t00-00-05\n\n── マイクをミュート 00:00:30〜00:01:30 ──\n")
        #expect(TranscriptMarkdown.render(us, pauses: []) == TranscriptMarkdown.render(us, pauses: [], micMutes: []))
    }

    @Test func theRecordingReportNamesTheMuteEvents() throws {
        var m = Samples.manifest
        m.tracks = []
        let dir = URL(filePath: "/nonexistent/meeting")
        let report = try RecordingReport.make(manifest: m, manifestURL: dir.appending(path: "manifest.json"), meetingDirectory: dir,
                                              statistics: [:], events: [.microphoneMuted(t(1)), .microphoneUnmuted(t(2))],
                                              micPermission: .authorized)
        #expect(report.events == ["microphoneMuted", "microphoneUnmuted"])
    }
}
