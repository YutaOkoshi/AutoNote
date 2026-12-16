import Testing
import Foundation
import CoreAudio
import Synchronization
@testable import AutoNoteCore
import AutoNoteTestSupport

/// Collects chunks handed to `onBuffer` from the drain task.
private final class ChunkCollector: Sendable {
    private let chunks = Mutex<[AudioChunk]>([])
    var all: [AudioChunk] { chunks.withLock { $0 } }
    var onBuffer: @Sendable (AudioChunk) -> Void { { chunk in self.chunks.withLock { $0.append(chunk) } } }
}

@Suite struct ProcessTapSourceTests {
    @Test func startCallsHardwareInOrder() async throws {
        let hw = FakeTapHardware(); let src = ProcessTapSource(clock: .fake(), hardware: hw, excludeBundleIDs: ["com.yutaokoshi.autonote"])
        try await src.start { _ in }
        #expect(hw.calls == ["createTap", "tapFormat", "createAggregate", "createIOProc", "start"])
        #expect(hw.lastTapSpec?.excludeBundleIDs == ["com.yutaokoshi.autonote"])
        await src.stop()
    }

    // MARK: Permission (no tap without it)

    private func source(_ hw: FakeTapHardware, _ permission: FakeSystemAudioPermission,
                        startTimeout: Duration = .seconds(10)) -> ProcessTapSource {
        ProcessTapSource(clock: .fake(), hardware: hw, permission: permission, startTimeout: startTimeout)
    }

    @Test func aDeniedPermissionCreatesNoTapAndSaysWhy() async throws {
        let hw = FakeTapHardware(); let permission = FakeSystemAudioPermission(.denied)
        let src = source(hw, permission)
        await #expect(throws: AudioSourceError.systemAudioPermission(.denied)) { try await src.start { _ in } }
        #expect(hw.calls.isEmpty)                    // nothing was asked of the audio server
        #expect(permission.requestCount == 0)        // a denial is not asked about again
        // The source is idle again, not stuck in a start: the next try gets the same answer.
        await #expect(throws: AudioSourceError.systemAudioPermission(.denied)) { try await src.start { _ in } }
        await src.stop()
        #expect(hw.calls.isEmpty)
    }

    @Test func anUndeterminedPermissionIsAskedForAndTheTapIsCreatedOnceGranted() async throws {
        let hw = FakeTapHardware(); let permission = FakeSystemAudioPermission(.notDetermined, answer: true)
        let src = source(hw, permission)
        try await src.start { _ in }
        #expect(permission.requestCount == 1)
        #expect(hw.calls == ["createTap", "tapFormat", "createAggregate", "createIOProc", "start"])
        await src.stop()
    }

    @Test func anUndeterminedPermissionThatIsRefusedCreatesNoTap() async throws {
        let hw = FakeTapHardware(); let permission = FakeSystemAudioPermission(.notDetermined, answer: false)
        let src = source(hw, permission)
        await #expect(throws: AudioSourceError.systemAudioPermission(.denied)) { try await src.start { _ in } }
        #expect(permission.requestCount == 1)
        #expect(hw.calls.isEmpty)
    }

    /// The dialog is left unanswered: the start gives up after `startTimeout` without having touched the audio server.
    @Test func anUnansweredPermissionDialogEndsTheStartWithoutATap() async throws {
        let hw = FakeTapHardware(); let permission = FakeSystemAudioPermission(.notDetermined, answer: nil)
        let src = source(hw, permission, startTimeout: .milliseconds(50))
        await #expect(throws: AudioSourceError.systemAudioPermission(.notDetermined)) { try await src.start { _ in } }
        #expect(permission.requestCount == 1)
        #expect(hw.calls.isEmpty)
    }

    /// The request comes back refused at once and nothing is on record (no dialog was shown, as a managed Mac may
    /// do): that is not "asked and not answered", and not a denial either. The check has told nothing, so the tap is
    /// created as before the check existed.
    @Test func aRequestRefusedWithoutARecordGoesAhead() async throws {
        let hw = FakeTapHardware(); let permission = FakeSystemAudioPermission(.notDetermined, answer: false, recordsAnswer: false)
        let src = source(hw, permission)
        try await src.start { _ in }
        #expect(permission.requestCount == 1 && permission.status() == .notDetermined)
        #expect(hw.calls == ["createTap", "tapFormat", "createAggregate", "createIOProc", "start"])
        await src.stop()
    }

    /// The system does not say (the check is unavailable): as before the check existed, the tap is created.
    @Test func anUnknownPermissionGoesAhead() async throws {
        let hw = FakeTapHardware(); let permission = FakeSystemAudioPermission(.unknown)
        let src = source(hw, permission)
        try await src.start { _ in }
        #expect(permission.requestCount == 0)
        #expect(hw.calls.first == "createTap")
        await src.stop()
    }

    @Test func tccPreflightResultsMapToStatuses() {
        #expect(TCCSystemAudioPermission.status(preflight: 0) == .authorized)
        #expect(TCCSystemAudioPermission.status(preflight: 1) == .denied)
        #expect(TCCSystemAudioPermission.status(preflight: 2) == .notDetermined)
        #expect(TCCSystemAudioPermission.status(preflight: 3) == .unknown)
        #expect(TCCSystemAudioPermission.status(preflight: -1) == .unknown)
    }

    @Test func tapOnlyAggregateHasNoOutputDevice() {
        let d = ProcessTapSource.aggregateDescription(tapUUID: "T", layout: .tapOnly, outputUID: nil)
        #expect(d[kAudioAggregateDeviceSubDeviceListKey] == nil && d[kAudioAggregateDeviceMainSubDeviceKey] == nil)
        #expect(d[kAudioAggregateDeviceIsPrivateKey] as? Bool == true)
        #expect((d[kAudioAggregateDeviceUIDKey] as? String)?.hasPrefix("com.yutaokoshi.autonote.tap.") == true)
    }

    /// With auto-start the tap waits for the first sound, and macOS makes other apps' microphone starts wait behind it
    /// (Zoom could not join while AutoNote recorded on a quiet Mac). It must be off in every layout.
    @Test func theAggregateNeverWaitsForTheFirstSound() async throws {
        for layout in [AggregateLayout.tapOnly, .withOutputClock] {
            let d = ProcessTapSource.aggregateDescription(tapUUID: "T", layout: layout, outputUID: "O")
            #expect(d[kAudioAggregateDeviceTapAutoStartKey] as? Bool == false)
        }
        // And that is the dictionary a recording hands to Core Audio.
        let hw = FakeTapHardware(); let src = ProcessTapSource(clock: .fake(), hardware: hw)
        try await src.start { _ in }
        #expect(hw.lastAggregateDescription?[kAudioAggregateDeviceTapAutoStartKey] as? Bool == false)
        await src.stop()
    }

    @Test func failureMidwayTearsDownCreatedObjects() async {
        let hw = FakeTapHardware(); hw.failOn = "createAggregate"
        let error = await #expect(throws: AudioSourceError.self) { try await ProcessTapSource(clock: .fake(), hardware: hw).start { _ in } }
        #expect(hw.calls.suffix(1) == ["destroyTap"])
        #expect(hw.calls == ["createTap", "tapFormat", "createAggregate", "destroyTap"])
        #expect(error == .coreAudio(call: "createAggregate", status: -1))
    }

    @Test func failureAtStartTearsDownEverything() async {
        let hw = FakeTapHardware(); hw.failOn = "start"
        let error = await #expect(throws: AudioSourceError.self) { try await ProcessTapSource(clock: .fake(), hardware: hw).start { _ in } }
        #expect(hw.calls == ["createTap", "tapFormat", "createAggregate", "createIOProc", "start", "destroyIOProc", "destroyAggregate", "destroyTap"])
        #expect(error == .coreAudio(call: "start", status: -1))
    }

    @Test func secondStartThrowsAlreadyStarted() async throws {
        let hw = FakeTapHardware(); let src = ProcessTapSource(clock: .fake(), hardware: hw)
        try await src.start { _ in }
        await #expect(throws: AudioSourceError.alreadyStarted) { try await src.start { _ in } }
        #expect(hw.calls.filter { $0 == "createTap" }.count == 1)
        await src.stop()
    }

    @Test func stopTearsDownInOrder() async throws {
        let hw = FakeTapHardware(); let src = ProcessTapSource(clock: .fake(), hardware: hw)
        try await src.start { _ in }
        await src.stop()
        #expect(hw.calls.suffix(4) == ["stop", "destroyIOProc", "destroyAggregate", "destroyTap"])
    }

    @Test func deliversConvertedChunks() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); let out = ChunkCollector()
        let src = ProcessTapSource(clock: .fake(host), hardware: hw)
        try await src.start(onBuffer: out.onBuffer)
        for i in 0..<100 {
            hw.fire(frames: 480, hostTime: host.hostTime(atSeconds: Double(i) * 0.01), sampleTime: Double(i * 480), value: 0.25)
        }
        await src.stop()
        let total = out.all.reduce(0) { $0 + $1.samples.count }
        #expect(abs(total - 16_000) <= 48)
        #expect(out.all.allSatisfy { $0.track == .system })
    }

    /// A Bluetooth headset on its call profile: the tap still says 48 kHz stereo while the aggregate delivers 16 kHz
    /// mono. Read as what the tap says, a second would come out as a third of one.
    @Test func samplesAreReadInTheFormatTheAggregateDelivers() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); let out = ChunkCollector()
        hw.streamFormat = FakeTapHardware.float32(rate: 16_000, channels: 1)
        let src = ProcessTapSource(clock: .fake(host), hardware: hw)
        try await src.start(onBuffer: out.onBuffer)
        for i in 0..<100 {
            hw.fire(frames: 160, hostTime: host.hostTime(atSeconds: Double(i) * 0.01), sampleTime: Double(i * 160), value: 0.25)
        }
        await src.stop()
        let total = out.all.reduce(0) { $0 + $1.samples.count }
        #expect(abs(total - 16_000) <= 48)
    }

    /// A stream format this code cannot read says nothing about the tap: its own format is used, as before.
    @Test func anUnusableStreamFormatFallsBackToTheTaps() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); let out = ChunkCollector()
        let src = ProcessTapSource(clock: .fake(host), hardware: hw)
        var unusable = FakeTapHardware.float32(rate: 0, channels: 2); unusable.mBitsPerChannel = 16
        hw.streamFormat = unusable
        try await src.start(onBuffer: out.onBuffer)
        for i in 0..<100 {
            hw.fire(frames: 480, hostTime: host.hostTime(atSeconds: Double(i) * 0.01), sampleTime: Double(i * 480), value: 0.25)
        }
        await src.stop()
        #expect(abs(out.all.reduce(0) { $0 + $1.samples.count } - 16_000) <= 48)
    }

    @Test func chunkStartFollowsHostTimeAcrossGap() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); let out = ChunkCollector()
        let src = ProcessTapSource(clock: .fake(host), hardware: hw)
        try await src.start(onBuffer: out.onBuffer)
        for i in 0..<50 {
            hw.fire(frames: 480, hostTime: host.hostTime(atSeconds: Double(i) * 0.01), sampleTime: Double(i * 480), value: 0.25)
        }
        for i in 0..<50 {
            hw.fire(frames: 480, hostTime: host.hostTime(atSeconds: 5.0 + Double(i) * 0.01), sampleTime: Double((50 + i) * 480), value: 0.25)
        }
        await src.stop()
        let second = try #require(out.all.first { $0.start.seconds >= 4.0 })
        #expect(abs(second.start.seconds - 5.0) <= 0.02)
    }

    @Test func gapFlushesPreGapSamplesAtExpectedEnd() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); let out = ChunkCollector()
        let src = ProcessTapSource(clock: .fake(host), hardware: hw)
        try await src.start(onBuffer: out.onBuffer)
        for i in 0..<50 {
            hw.fire(frames: 480, hostTime: host.hostTime(atSeconds: Double(i) * 0.01), sampleTime: Double(i * 480), value: 0.25)
        }
        for i in 0..<50 {
            hw.fire(frames: 480, hostTime: host.hostTime(atSeconds: 5.0 + Double(i) * 0.01), sampleTime: Double((50 + i) * 480), value: 0.25)
        }
        await src.stop()
        // Record chunks before the gap start at 0.00 ... 0.49; the flushed tail starts at the expected end, 0.50.
        let gapChunk = try #require(out.all.first { $0.start.seconds > 0.495 && $0.start.seconds < 4.0 })
        #expect(abs(gapChunk.start.seconds - 0.5) <= 0.02)
        let total = out.all.reduce(0) { $0 + $1.samples.count }
        #expect(abs(total - 16_000) <= 48)
    }

    // The four tests below are about a hardware call that hangs. The fake's call does not return until the test
    // releases it, so the verdict is the order ("the source came back while the call was still held"), not a time.

    @Test func stopReturnsWithinTimeoutWhenTeardownBlocks() async throws {
        let hw = FakeTapHardware(); hw.teardownHold.hold()
        defer { hw.teardownHold.release() }
        let src = ProcessTapSource(clock: .fake(), hardware: hw, stopTimeout: .milliseconds(200))
        try await src.start { _ in }
        await src.stop()
        #expect(!hw.teardownHold.expired)                           // stop gave up waiting; the teardown never returned
        #expect(hw.calls.contains("stop") && !hw.calls.contains("destroyIOProc"))
    }

    /// A call that does not come back must not keep the tap: another app's microphone may be waiting behind it. The
    /// aggregate and the tap are destroyed from another queue, and the late call destroys nothing twice.
    @Test func aStopThatHangsStillLetsGoOfTheTap() async throws {
        let hw = FakeTapHardware(); hw.stopHold.hold()
        defer { hw.stopHold.release() }
        let src = ProcessTapSource(clock: .fake(), hardware: hw, stopTimeout: .milliseconds(200))
        try await src.start { _ in }
        await src.stop()
        try await waitUntil { hw.calls.contains("destroyTap") }
        #expect(!hw.stopHold.expired)                               // while `stop` was still held
        #expect(hw.calls.suffix(3) == ["stop", "destroyAggregate", "destroyTap"])
        hw.stopHold.release()
        try await waitUntil { await src.controlQueueIsIdle() }
        #expect(hw.calls.suffix(3) == ["stop", "destroyAggregate", "destroyTap"])
    }

    /// Even the destruction of the aggregate may hang; the tap, which is what others wait behind, goes all the same.
    @Test func theTapGoesEvenWhenItsAggregateCannotBeDestroyed() async throws {
        let hw = FakeTapHardware(); hw.startHold.hold(); hw.destroyAggregateHold.hold()
        defer { hw.startHold.release(); hw.destroyAggregateHold.release() }
        let src = ProcessTapSource(clock: .fake(), hardware: hw, startTimeout: .milliseconds(200))
        await #expect(throws: AudioSourceError.timedOut(call: "AudioDeviceStart")) { try await src.start { _ in } }
        try await waitUntil { hw.calls.contains("destroyTap") }
        #expect(!hw.startHold.expired && !hw.destroyAggregateHold.expired)
        #expect(hw.calls.suffix(2) == ["destroyAggregate", "destroyTap"])
    }

    /// A bring-up that waited in line until its source gave up makes nothing at all.
    @Test func aBringUpThatWaitedTooLongInLineCreatesNoTap() async throws {
        let hw = FakeTapHardware(); hw.stopHold.hold()
        defer { hw.stopHold.release() }
        let src = ProcessTapSource(clock: .fake(), hardware: hw, stopTimeout: .milliseconds(200), startTimeout: .milliseconds(200))
        try await src.start { _ in }
        await src.stop()                                            // holds the control queue
        await #expect(throws: AudioSourceError.timedOut(call: "AudioDeviceStart")) { try await src.start { _ in } }
        hw.stopHold.release()
        try await waitUntil { await src.controlQueueIsIdle() }
        #expect(hw.calls.filter { $0 == "createTap" }.count == 1)
    }

    @Test func startTimesOutWhenHardwareStartBlocks() async {
        let hw = FakeTapHardware(); hw.startHold.hold()
        defer { hw.startHold.release() }
        let src = ProcessTapSource(clock: .fake(), hardware: hw, startTimeout: .milliseconds(200))
        let error = await #expect(throws: AudioSourceError.self) { try await src.start { _ in } }
        #expect(error == .timedOut(call: "AudioDeviceStart"))
        // Idle again: a second start is admitted instead of throwing alreadyStarted. It queues behind the still-blocked
        // late bring-up on the serial control queue, so it times out as well.
        await #expect(throws: AudioSourceError.timedOut(call: "AudioDeviceStart")) { try await src.start { _ in } }
        #expect(!hw.startHold.expired)                              // both gave up while the first start was still held
    }

    @Test func stopAfterTimedOutStartReturnsPromptly() async throws {
        let hw = FakeTapHardware(); hw.startHold.hold()
        defer { hw.startHold.release() }
        let src = ProcessTapSource(clock: .fake(), hardware: hw, startTimeout: .milliseconds(200))
        await #expect(throws: AudioSourceError.timedOut(call: "AudioDeviceStart")) { try await src.start { _ in } }
        await src.stop()
        #expect(!hw.startHold.expired)                              // stop did not wait for the bring-up
        // The half-made tap is gone while the start is still held; the late bring-up has nothing left to undo.
        try await waitUntil { hw.calls.contains("destroyTap") }
        #expect(!hw.startHold.expired)
        hw.startHold.release()
        try await waitUntil { await src.controlQueueIsIdle() }
        #expect(hw.calls == ["createTap", "tapFormat", "createAggregate", "createIOProc", "start", "destroyAggregate", "destroyTap"])
    }

    /// The call that hangs is the creation itself: what it makes after the start gave up is destroyed as it arrives,
    /// and nothing more is created.
    @Test func anObjectCreatedAfterTheStartGaveUpIsDestroyedAtOnce() async throws {
        let hw = FakeTapHardware(); hw.createTapHold.hold()
        defer { hw.createTapHold.release() }
        let src = ProcessTapSource(clock: .fake(), hardware: hw, startTimeout: .milliseconds(200))
        await #expect(throws: AudioSourceError.timedOut(call: "AudioDeviceStart")) { try await src.start { _ in } }
        #expect(hw.calls == ["createTap"])
        hw.createTapHold.release()
        try await waitUntil { hw.calls.contains("destroyTap") }
        try await waitUntil { await src.controlQueueIsIdle() }
        #expect(hw.calls == ["createTap", "destroyTap"])
    }

    @Test @MainActor func stopFromMainActorDoesNotBlockMainThread() async throws {
        let hw = FakeTapHardware(); hw.teardownHold.hold()
        defer { hw.teardownHold.release() }
        let src = ProcessTapSource(clock: .fake(), hardware: hw, stopTimeout: .milliseconds(200))
        try await src.start { _ in }
        await src.stop()
        #expect(!hw.teardownHold.expired)
        #expect(hw.calls.contains("stop") && !hw.calls.contains("destroyIOProc"))
    }

    @Test func statisticsCountCallbacksAndDrops() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware()
        let src = ProcessTapSource(clock: .fake(host), hardware: hw)
        try await src.start { _ in }
        for i in 0..<3 {
            hw.fire(frames: 480, hostTime: host.hostTime(atSeconds: Double(i) * 0.01), sampleTime: Double(i * 480), value: 0.1)
        }
        await src.stop()
        let stats = await src.statistics()
        #expect(stats.callbacks == 3 && stats.frames == 1440 && stats.droppedFrames == 0)
    }
}
