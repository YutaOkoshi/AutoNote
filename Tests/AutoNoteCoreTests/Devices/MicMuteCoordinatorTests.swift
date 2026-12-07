import Testing
import Foundation
@testable import AutoNoteCore
import AutoNoteTestSupport

@Suite(.timeLimit(.minutes(1))) struct MicMuteCoordinatorTests {
    @Test func muteReachesTheRecorderAndShowsInTheSnapshot() async throws {
        let h = try await CoordinatorHarness()
        let c = h.coordinator
        try await c.manualStart(language: nil, origin: .menu)
        let snapshots = await c.snapshots()
        #expect(await !c.current().micMuted)
        try await c.setMicrophoneMuted(true, origin: .hotkey)
        #expect(await c.current() == RecorderSnapshot(state: .recording, meetingID: MeetingID(rawValue: "fake-meeting-1"), startedAt: CoordinatorHarness.base, isManual: true, language: .ja, micMuted: true))
        try await c.setMicrophoneMuted(true, origin: .hotkey)                    // already muted: the recorder is not asked
        #expect(await h.recorder.muteCalls == [true])
        // Held through a pause and a resume.
        await c.pause(origin: .menu)
        let paused = await c.current()
        #expect(paused.micMuted && paused.state == .paused)
        await c.resume(origin: .menu)
        #expect(await c.current().micMuted)
        try await c.setMicrophoneMuted(false, origin: .cli)
        #expect(await !c.current().micMuted)
        #expect(await h.recorder.muteCalls == [true, false])
        #expect(await h.recorder.stopCount == 0)                                 // nothing else was done to the recorder
        #expect(await h.recorder.detachCount == 0)
        var seen: [Bool] = []
        for await snapshot in snapshots {
            seen.append(snapshot.micMuted)
            if seen.count == 5 { break }
        }
        #expect(seen == [false, true, true, true, false])                       // start, mute, pause, resume, unmute
    }

    @Test func theNextRecordingStartsUnmuted() async throws {
        let h = try await CoordinatorHarness()
        let c = h.coordinator
        try await c.manualStart(language: nil, origin: .menu)
        try await c.setMicrophoneMuted(true, origin: .menu)
        await c.stop(origin: .menu)
        let s = await c.current()
        #expect(s.state == .idle && !s.micMuted)
        try await c.manualStart(language: nil, origin: .menu)
        #expect(await !c.current().micMuted)
        try await c.setMicrophoneMuted(true, origin: .menu)                      // the recorder is asked again
        #expect(await h.recorder.muteCalls == [true, true])
    }

    @Test func muteIsRefusedWithoutARecordingAndAFailureLeavesItUnmuted() async throws {
        let h = try await CoordinatorHarness()
        let c = h.coordinator
        await #expect(throws: AutoRecordError.notRecording) { try await c.setMicrophoneMuted(true, origin: .cli) }
        await c.handle(.added(h.A))                                             // counting down: still not recording
        await #expect(throws: AutoRecordError.notRecording) { try await c.setMicrophoneMuted(true, origin: .cli) }
        #expect(await h.recorder.muteCalls.isEmpty)
        await h.timer.advance(by: 5)
        await h.recorder.failMute()
        await #expect(throws: RecordingError.notRecording) { try await c.setMicrophoneMuted(true, origin: .cli) }
        #expect(await !c.current().micMuted)
    }

    /// In the grace period (the headset is gone) the mute can still be set and taken back.
    @Test func muteWorksInTheGracePeriod() async throws {
        let h = try await CoordinatorHarness()
        let c = h.coordinator
        await h.startAutoRecording()
        await c.handle(.removed(h.A))
        #expect(await c.current().state == .grace)
        try await c.setMicrophoneMuted(true, origin: .menu)
        #expect(await c.current().micMuted)
        await c.handle(.added(h.A))                                             // back: recording again, still muted
        try await h.waitUntil { await h.recorder.attachCalls == [h.A.deviceUID] }
        let s = await c.current()
        #expect(s.state == .recording && s.micMuted)
    }

    @Test func thePortMapsTheErrors() async throws {
        let h = try await CoordinatorHarness()
        let port = CoordinatorRecorderPort(coordinator: h.coordinator)
        await #expect(throws: AppCommandError.notRecording) { try await port.setMicrophoneMuted(true, origin: .cli) }
        try await port.start(language: nil, origin: .cli)
        try await port.setMicrophoneMuted(true, origin: .cli)
        #expect(await port.current().micMuted)
        try await port.setMicrophoneMuted(false, origin: .cli)
        #expect(await !port.current().micMuted)
        await h.recorder.failMute()
        await #expect(throws: AppCommandError.notRecording) { try await port.setMicrophoneMuted(true, origin: .cli) }
    }
}
