import Testing
import Foundation
import CoreAudio
import Synchronization
@testable import AutoNoteCore
import AutoNoteTestSupport

private final class TapChunks: Sendable {
    private let chunks = Mutex<[AudioChunk]>([])
    var all: [AudioChunk] { chunks.withLock { $0 } }
    var onBuffer: @Sendable (AudioChunk) -> Void { { chunk in self.chunks.withLock { $0.append(chunk) } } }
}

private final class Seconds: Sendable {
    private let values = Mutex<[Int]>([])
    var all: [Int] { values.withLock { $0 } }
    func add(_ s: Int) { values.withLock { $0.append(s) } }
}

/// The watchdog looks every 5 ms of wall time; every threshold is on the meeting timeline (`FakeHostClock`), at the
/// production values, so a test moves the clock instead of sleeping.
let tapRecoveryTestPolicy = SystemTapRecoveryPolicy(checkInterval: .milliseconds(5))

/// Calls the tap's IOProc with 10 ms of `value` every 5 ms of wall time, stamped with the fake clock's current time.
func feedTap(_ hw: FakeTapHardware, host: FakeHostClock, value: @escaping @Sendable () -> Float) -> Task<Void, Never> {
    Task.detached {
        var sample = 0.0
        while !Task.isCancelled {
            hw.fire(frames: 480, hostTime: host.hostTime(), sampleTime: sample, value: value())
            sample += 480
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

private func creations(_ hw: FakeTapHardware) -> Int { hw.calls.filter { $0 == "createTap" }.count }
private func destructions(_ hw: FakeTapHardware) -> Int { hw.calls.filter { $0 == "destroyTap" }.count }

/// True once the source has finished its `n`th rebuild (the clock may move again: the next wait starts when a
/// rebuild ends).
private func rebuilt(_ src: ProcessTapSource, _ n: Int) async -> Bool {
    await soon { await src.finishedRebuilds == n }
}

/// Waits until the watchdog has looked twice more: the second look is wholly at the current clock reading. Also
/// needed right after `start`: "another process has been playing since" is the time of the first look that saw it.
/// With `fed`, the order is one look, two more callbacks drained, two looks: every look after the first one reads
/// the clock where it is now, and the last one began after the callbacks, so a look at the current time has seen
/// them (callbacks first, and the look that sees them may have read the clock before it moved; they then count for
/// the old time). Returns early once `done` (a rebuild under way holds the looks back).
///
/// When a wait runs out of patience (`soon`), the looks or the callbacks have stopped coming and what the test
/// checks next would be about a state that was never reached: `settle` records an issue at the line of the call.
func settle(_ src: ProcessTapSource, fed: Bool = false, sourceLocation: SourceLocation = #_sourceLocation,
            or done: () -> Bool = { false }) async {
    guard !testIsOutOfPatience else { return }
    var waitingFor = "two looks of the watchdog"
    var settled = false
    if !fed {
        settled = await looks(src, 2, or: done)
    } else if await looks(src, 1, or: done) {
        waitingFor = "two more callbacks"
        let drained = src.health?.callbacks ?? 0
        if await soon({ done() || (src.health?.callbacks ?? 0) >= drained + 2 }) {
            waitingFor = "two looks of the watchdog after the callbacks"
            settled = await looks(src, 2, or: done)
        }
    }
    guard !settled else { return }
    Issue.record("""
        settle: \(waitingFor) did not come within \(testPatience) (watchdog looks so far: \(await src.watchdogLooks), \
        callbacks: \(src.health?.callbacks ?? 0), rebuilds finished: \(String(describing: await src.finishedRebuilds)))
        """, sourceLocation: sourceLocation)
}

/// The tests of this file and of `RecordingSessionAudioLossTests` that used up their patience. A test waits up to
/// 140 times (`settle`, `rebuilt`, `soon`); if each wait had its own `testPatience`, a watchdog that stopped looking
/// would cost one test hours and the run its time limit, with no name. So a test has one `testPatience`: the first
/// wait that runs out marks the test, and every later wait of it asks once and returns.
private let testsOutOfPatience = Mutex<Set<Test.ID>>([])

private var testIsOutOfPatience: Bool {
    guard let test = Test.current?.id else { return false }
    return testsOutOfPatience.withLock { $0.contains(test) }
}

/// Waits until `condition` holds, asking every 2 ms (`settle` runs hundreds of times in one test). False when the
/// test's patience ran out, now or in an earlier wait.
func soon(_ condition: () async -> Bool) async -> Bool {
    guard !testIsOutOfPatience else { return await condition() }
    let patience = ContinuousClock.now + testPatience
    while !(await condition()) {
        guard ContinuousClock.now < patience else {
            if let test = Test.current?.id { testsOutOfPatience.withLock { _ = $0.insert(test) } }
            return false
        }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return true
}

private func looks(_ src: ProcessTapSource, _ more: Int, or done: () -> Bool) async -> Bool {
    let before = await src.watchdogLooks
    return await soon {
        if done() { return true }
        return await src.watchdogLooks >= before + more
    }
}


/// The time limit is a backstop for a wait that some helper does not end: the test then fails by name.
@Suite(.timeLimit(.minutes(10))) struct ProcessTapRecoveryTests {
    private func source(_ hw: FakeTapHardware, _ host: FakeHostClock,
                        _ tweak: (inout SystemTapRecoveryPolicy) -> Void = { _ in }) -> ProcessTapSource {
        var policy = tapRecoveryTestPolicy
        tweak(&policy)
        return ProcessTapSource(clock: .fake(host), hardware: hw, excludeBundleIDs: ["com.yutaokoshi.autonote"],
                                stopTimeout: .seconds(2), policy: policy)
    }

    /// For the tests of the zero watch, which move the clock by seconds at a time while callbacks flow: the stall
    /// watch is out of reach. A look that falls between a jump of two seconds or more and the next callback sees that
    /// long without callbacks and rebuilds for a stall, which is not what these tests are about (and ended some of
    /// them on a loaded machine). `keepsTheTapWhileAudioFlows` covers the stall watch under flowing callbacks.
    private func zeroWatch(_ hw: FakeTapHardware, _ host: FakeHostClock,
                           _ tweak: (inout SystemTapRecoveryPolicy) -> Void = { _ in }) -> ProcessTapSource {
        source(hw, host) { $0.stallTimeout = 1_000_000; tweak(&$0) }
    }

    @Test func rebuildsWithinFiveSecondsWhenOnlyZerosArriveWhileAnotherProcessPlays() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true
        let src = zeroWatch(hw, host)
        try await src.start { _ in }
        await settle(src)
        let feeder = feedTap(hw, host: host) { 0 }
        await settle(src, fed: true)                             // callbacks flow before the clock moves
        defer { feeder.cancel() }
        host.advance(4.0)
        await settle(src, fed: true)
        #expect(creations(hw) == 1)                              // not yet: 4 s of zeros
        host.advance(1.1)
        #expect(await soon { creations(hw) == 2 })     // 5.1 s: torn down and created again
        #expect(hw.lastExcludedBundleIDs == ["com.yutaokoshi.autonote"])
        #expect(src.health?.restarts == 1)
        await src.stop()
        #expect(creations(hw) == destructions(hw))
    }

    /// Zeros right after the default output changed (headphones plugged in, a display's speakers): the usual moment
    /// for a tap to go deaf, so the wait is 2 s instead of 5.
    @Test func rebuildsAfterTwoSecondsOfZerosWhenTheOutputDeviceChanged() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true; hw.outputRoute = "speakers"
        let src = zeroWatch(hw, host)
        try await src.start { _ in }
        await settle(src)
        let feeder = feedTap(hw, host: host) { 0 }
        await settle(src, fed: true)
        defer { feeder.cancel() }
        host.advance(1.0)
        await settle(src, fed: true)
        hw.outputRoute = "headphones"
        await settle(src, fed: true)                             // the change is seen at 1.0 s
        host.advance(1.5)
        await settle(src, fed: true)
        #expect(await src.finishedRebuilds == 0)                 // 1.5 s after the change: not yet
        host.advance(0.6)
        #expect(await rebuilt(src, 1))                           // 2.1 s after it, 3.1 s into the zeros
        host.advance(4.0)
        await settle(src, fed: true)
        #expect(await src.finishedRebuilds == 1)                 // one early rebuild per change; then the usual waits
        await src.stop()
        #expect(creations(hw) == destructions(hw))
    }

    /// The usual case: sound flowed until the very moment the output changed, and zeros from then on.
    @Test func rebuildsTwoSecondsAfterTheOutputDeviceChangedWhenSoundFlowedUntilThen() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true; hw.outputRoute = "speakers"
        let level = Mutex<Float>(0.25)
        let src = zeroWatch(hw, host)
        try await src.start { _ in }
        await settle(src)
        let feeder = feedTap(hw, host: host) { level.withLock { $0 } }
        await settle(src, fed: true)
        defer { feeder.cancel() }
        // A second at a time: a look that finds no new callback after a longer jump would take it for a stall.
        for _ in 0..<10 { host.advance(1); await settle(src, fed: true) }   // 10 s of sound
        level.withLock { $0 = 0 }; hw.outputRoute = "headphones"
        await settle(src, fed: true); await settle(src, fed: true)   // the change is seen with sound just before it
        host.advance(1.5)
        await settle(src, fed: true)
        #expect(await src.finishedRebuilds == 0)                 // 1.5 s after the change: not yet
        host.advance(0.7)
        #expect(await rebuilt(src, 1))                           // 2.2 s after it, not 5
        await src.stop()
        #expect(creations(hw) == destructions(hw))
    }

    /// Zeros already past their first rebuild when the output changes: the change still gets its 2 s to settle.
    @Test func aChangeOfTheOutputDeviceDuringZerosWaitsItsTwoSecondsToo() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true; hw.outputRoute = "speakers"
        let src = zeroWatch(hw, host)
        try await src.start { _ in }
        await settle(src)
        let feeder = feedTap(hw, host: host) { 0 }
        await settle(src, fed: true)
        defer { feeder.cancel() }
        host.advance(5.1)
        #expect(await rebuilt(src, 1))                           // the next one would be 10 s later
        host.advance(1.0)
        await settle(src, fed: true)
        hw.outputRoute = "headphones"
        await settle(src, fed: true); await settle(src, fed: true)
        #expect(await src.finishedRebuilds == 1)                 // not at once
        host.advance(1.5)
        await settle(src, fed: true)
        #expect(await src.finishedRebuilds == 1)                 // 1.5 s after the change: not yet
        host.advance(0.7)
        #expect(await rebuilt(src, 2))                           // 2.2 s after it
        await src.stop()
        #expect(creations(hw) == destructions(hw))
    }

    /// Paused: nothing is being written, so zeros are nobody's loss. No rebuild, nothing told, and the wait starts
    /// over at the resume.
    @Test func whileTheRecordingIsPausedZerosCauseNoRebuild() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true
        let src = zeroWatch(hw, host)
        let notArriving = Seconds()
        src.health?.setNotArrivingObserver { notArriving.add($0 ?? -1) }
        try await src.start { _ in }
        await settle(src)
        let feeder = feedTap(hw, host: host) { 0 }
        await settle(src, fed: true)
        defer { feeder.cancel() }
        host.advance(2.0)
        await settle(src, fed: true)
        src.health?.setPaused(true)
        await settle(src, fed: true)
        for _ in 0..<20 { host.advance(10); await settle(src, fed: true) }   // 200 s of zeros while paused
        #expect(await src.finishedRebuilds == 0)
        #expect(notArriving.all.isEmpty)
        src.health?.setPaused(false)
        await settle(src, fed: true)
        host.advance(4.0)
        await settle(src, fed: true)
        #expect(await src.finishedRebuilds == 0)                 // 4 s after the resume: not yet
        host.advance(1.1)
        #expect(await rebuilt(src, 1))
        await src.stop()
    }

    /// Plain silence: nobody plays, so zeros (or no callbacks at all, as an idle tap delivers) are what is expected.
    @Test func doesNotRebuildWhileNobodyPlays() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = false
        let src = source(hw, host)
        let failure = FailureMessage()
        src.health?.setFailureObserver { failure.set($0) }
        try await src.start { _ in }
        await settle(src)
        for _ in 0..<10 { host.advance(30); await settle(src) }     // 5 minutes without one callback
        #expect(creations(hw) == 1)
        let feeder = feedTap(hw, host: host) { 0 }
        await settle(src, fed: true)                             // callbacks flow before the clock moves
        for _ in 0..<10 { host.advance(30); await settle(src, fed: true) }   // 5 minutes of zeros
        feeder.cancel(); await feeder.value
        #expect(creations(hw) == 1)
        #expect(failure.message == nil)
        #expect(src.health?.restarts == 0)
        await src.stop()
    }

    /// A meeting in a room without a meeting app: the tap delivers zeros for half an hour. That is not a broken tap:
    /// no rebuild, nothing told, nothing counted as lost. A sound at the end is taken as it comes.
    @Test func halfAnHourOfSilentBuffersIsHealthy() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = false; hw.outputRoute = "speakers"
        let level = Mutex<Float>(0)
        let src = source(hw, host)
        let failure = FailureMessage(); let told = Seconds()
        src.health?.setFailureObserver { failure.set($0) }
        src.health?.setNotArrivingObserver { told.add($0 ?? -1) }
        try await src.start { _ in }
        await settle(src)
        let feeder = feedTap(hw, host: host) { level.withLock { $0 } }
        defer { feeder.cancel() }
        await settle(src, fed: true)
        for _ in 0..<60 { host.advance(30); await settle(src, fed: true) }
        #expect(src.health?.closeWindow().state == .nobodyPlaying)
        hw.othersPlaying = true; level.withLock { $0 = 0.25 }
        await settle(src, fed: true)
        for _ in 0..<10 { host.advance(1); await settle(src, fed: true) }
        #expect(creations(hw) == 1)
        #expect(src.health?.restarts == 0)
        #expect(failure.message == nil && told.all.isEmpty)
        let health = SourceHealth.summary(track: .system, sources: [try #require(src.health)], endSeconds: host.seconds(fromHostTicks: host.hostTime()))
        #expect(AudioLossRule.lostSeconds(health) == 0)
        await src.stop()
        #expect(creations(hw) == destructions(hw))
    }

    /// The aggregate's rate changes under a running tap (the headset switches to its call profile): the tap is built
    /// again for the new format, whoever plays, once, and neither the zeros' nor the stall's budget pays for it.
    @Test func aChangeOfTheDeliveredFormatRebuildsTheTapOnce() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = false
        hw.streamFormat = FakeTapHardware.float32(rate: 48_000, channels: 2)
        let src = source(hw, host)
        try await src.start { _ in }
        await settle(src)
        #expect(creations(hw) == 1)
        hw.streamFormat = FakeTapHardware.float32(rate: 16_000, channels: 1)
        #expect(await rebuilt(src, 1))
        for _ in 0..<5 { host.advance(30); await settle(src) }
        #expect(await src.finishedRebuilds == 1)
        hw.streamFormat = nil                                    // no answer is not a change
        for _ in 0..<5 { host.advance(30); await settle(src) }
        #expect(await src.finishedRebuilds == 1)
        await src.stop()
        #expect(creations(hw) == destructions(hw))
    }

    /// The shape of the Zoom hang: another app runs its microphone while this tap has not called back once. Said in the
    /// log once per stretch; nothing is rebuilt for it. A tap that calls back is never asked about.
    @Test func saysWhenAnotherAppsMicrophoneMayBeWaitingBehindATapThatHasNotStarted() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = false; hw.othersRunningInput = false
        let src = source(hw, host)
        try await src.start { _ in }
        await settle(src)
        host.advance(6); await settle(src)
        #expect(await src.inputWatchWarnings == 0)               // no callbacks, but nobody is waiting
        hw.othersRunningInput = true
        await settle(src)
        host.advance(4); await settle(src)
        #expect(await src.inputWatchWarnings == 0)               // 4 s: a start may take that long
        host.advance(1.1); await settle(src)
        #expect(await src.inputWatchWarnings == 1)
        for _ in 0..<5 { host.advance(30); await settle(src) }
        #expect(await src.inputWatchWarnings == 1)               // once per stretch
        #expect(creations(hw) == 1)

        let feeder = feedTap(hw, host: host) { 0 }               // the tap runs: whatever others do, it holds up nobody
        await settle(src, fed: true)
        let asked = hw.inputQuestions
        for _ in 0..<5 { host.advance(1); await settle(src, fed: true) }
        #expect(hw.inputQuestions == asked)
        feeder.cancel(); await feeder.value
        await settle(src)                                        // the last callbacks are seen before the clock moves
        host.advance(5.1); await settle(src); host.advance(5.1); await settle(src)
        #expect(await src.inputWatchWarnings == 2)               // and a later stretch is said again
        await src.stop()
    }

    /// A format that keeps flipping does not keep the audio server busy: rebuilds for it are spaced out.
    @Test func rebuildsForTheFormatAreSpacedOut() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = false
        let formats = [FakeTapHardware.float32(rate: 48_000, channels: 2), FakeTapHardware.float32(rate: 16_000, channels: 1)]
        hw.streamFormat = formats[0]
        let src = source(hw, host)
        try await src.start { _ in }
        await settle(src)
        hw.streamFormat = formats[1]
        #expect(await rebuilt(src, 1))
        hw.streamFormat = formats[0]
        await settle(src)
        #expect(await src.finishedRebuilds == 1)                 // not at once
        host.advance(2.1)
        #expect(await rebuilt(src, 2))
        hw.streamFormat = formats[1]
        host.advance(2.1); await settle(src)
        #expect(await src.finishedRebuilds == 2)                 // and further apart each time
        host.advance(2)
        #expect(await rebuilt(src, 3))
        await src.stop()
    }

    /// Asking the tap's own aggregate may hang where the question about other processes does not: the watch for zeros
    /// goes on without the format.
    @Test func aFormatThatCannotBeReadDoesNotStopTheWatchForZeros() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true
        let src = source(hw, host) { $0.probeTimeout = .milliseconds(50); $0.stallTimeout = 1_000 }
        try await src.start { _ in }
        await settle(src)
        hw.streamFormatHold.hold()
        defer { hw.streamFormatHold.release() }
        let feeder = feedTap(hw, host: host) { 0 }
        await settle(src, fed: true)
        host.advance(6); await settle(src, fed: true) { hw.calls.contains("destroyTap") }
        #expect(await soon { hw.calls.contains("destroyTap") })  // the rebuild for zeros began
        #expect(!hw.streamFormatHold.expired)
        hw.streamFormatHold.release()
        feeder.cancel(); await feeder.value
        await src.stop()
    }

    /// The aggregate's stream cannot be read before the tap runs, so the bring-up takes the tap's own format. The
    /// rebuild is for the format that was seen, not for what a fresh aggregate says: one, not one every two seconds.
    @Test func aFormatThatShowsOnlyAfterTheStartTakesOneRebuild() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = false
        hw.streamFormatWaitsForStart = true
        hw.streamFormat = FakeTapHardware.float32(rate: 16_000, channels: 1)
        let src = source(hw, host)
        try await src.start { _ in }
        #expect(await rebuilt(src, 1))
        for _ in 0..<5 { host.advance(30); await settle(src) }
        #expect(await src.finishedRebuilds == 1)
        await src.stop()
    }

    /// A tap that was delivering is down because the rebuild for its new format failed: it is tried again soon (a
    /// headset between two profiles), not after the zeros' long waits, and without using up the zeros' rebuilds.
    @Test func aFailedRebuildForTheFormatIsTriedAgainSoon() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = false
        hw.streamFormat = FakeTapHardware.float32(rate: 48_000, channels: 2)
        let src = source(hw, host)
        try await src.start { _ in }
        await settle(src)
        hw.failOn = "createAggregate"
        hw.streamFormat = FakeTapHardware.float32(rate: 16_000, channels: 1)
        #expect(await rebuilt(src, 1))
        host.advance(0.6)
        #expect(await rebuilt(src, 2))
        hw.failOn = nil
        host.advance(1.1)
        #expect(await rebuilt(src, 3))                           // up again
        for _ in 0..<5 { host.advance(30); await settle(src) }
        #expect(await src.finishedRebuilds == 3)
        await src.stop()
        #expect(hw.calls.filter { $0 == "createTap" }.count == hw.calls.filter { $0 == "destroyTap" }.count)
    }

    @Test func anUnknownAnswerAboutOtherProcessesNeverRebuilds() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = nil
        let src = source(hw, host)
        try await src.start { _ in }
        await settle(src)
        let feeder = feedTap(hw, host: host) { 0 }
        await settle(src, fed: true)                             // callbacks flow before the clock moves
        for _ in 0..<5 { host.advance(30); await settle(src, fed: true) }
        feeder.cancel(); await feeder.value
        #expect(creations(hw) == 1)
        await src.stop()
    }

    @Test func keepsTheTapWhileAudioFlows() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true
        let src = source(hw, host)
        try await src.start { _ in }
        await settle(src)
        let feeder = feedTap(hw, host: host) { 0.25 }
        await settle(src, fed: true)                             // callbacks flow before the clock moves
        // One second at a time: a look that falls between a jump of the clock and the next callback sees one second
        // without callbacks, which is not a stall (a jump of three was one, on a loaded machine).
        for _ in 0..<60 { host.advance(1); await settle(src, fed: true) }
        feeder.cancel(); await feeder.value
        await src.stop()
        #expect(creations(hw) == 1)
        #expect(src.health?.restarts == 0)
    }

    @Test func theZeroRebuildIntervalDoublesAndGoesBackToFiveSecondsOnceAudioReturns() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true
        let level = Mutex<Float>(0)
        let src = zeroWatch(hw, host)
        try await src.start { _ in }
        await settle(src)
        let feeder = feedTap(hw, host: host) { level.withLock { $0 } }
        await settle(src, fed: true)                             // callbacks flow before the clock moves
        defer { feeder.cancel() }
        host.advance(5.1)
        #expect(await rebuilt(src, 1))                           // first rebuild after 5 s
        host.advance(5.1)
        await settle(src, fed: true)
        #expect(await src.finishedRebuilds == 1)                 // the next one waits 10 s
        host.advance(5.0)
        #expect(await rebuilt(src, 2))
        host.advance(10.1)
        await settle(src, fed: true)
        #expect(await src.finishedRebuilds == 2)                 // then 20 s

        level.withLock { $0 = 0.25 }                             // audio is back on the rebuilt tap
        #expect(await soon { (src.health?.nonZeroCallbacks ?? 0) > 0 })
        await settle(src)
        level.withLock { $0 = 0 }
        let fired = await src.statistics().callbacks
        #expect(await soon { (src.health?.callbacks ?? 0) >= fired + 2 })   // the non-zero ones are all drained
        await settle(src)                                        // and seen at this time
        host.advance(5.1)
        #expect(await rebuilt(src, 3))                           // back to 5 s
        host.advance(10.1)
        #expect(await rebuilt(src, 4))                           // and the doubling starts over: 10 s next, not 40
        await src.stop()
        #expect(creations(hw) == destructions(hw))
    }

    /// Zeros may be plain silence from an app that keeps its output open (a meeting app from the moment it joins until
    /// somebody speaks): one stretch gets three rebuilds, then the tap is left alone. It never ends the source.
    @Test func aStretchOfZerosGetsThreeRebuildsThenTheTapIsLeftAloneAndTheOwnerIsToldOnceAfterAMinute() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true
        let src = zeroWatch(hw, host) { $0.maxRebuilds = 2; $0.maxConsecutiveFailures = 1 }
        let failure = FailureMessage(); let notArriving = Seconds()
        src.health?.setFailureObserver { failure.set($0) }
        src.health?.setNotArrivingObserver { notArriving.add($0 ?? -1) }
        try await src.start { _ in }
        await settle(src)
        let feeder = feedTap(hw, host: host) { 0 }
        await settle(src, fed: true)                             // callbacks flow before the clock moves
        defer { feeder.cancel() }
        host.advance(5.1)
        #expect(await soon { creations(hw) == 2 })
        #expect(notArriving.all.isEmpty)                         // 5 s is not a minute
        for _ in 0..<40 { host.advance(10); await settle(src, fed: true) }   // 400 s of zeros
        #expect(creations(hw) == 4)                              // the start and three rebuilds (5, 10, 20 s apart): no more
        #expect(src.health?.restarts == 3)
        #expect(failure.message == nil)
        #expect(notArriving.all.count == 1)
        #expect((notArriving.all.first ?? 0) >= 60)
        await src.stop()
        #expect(creations(hw) == destructions(hw))
    }

    /// The rebuilds a stretch of zeros has used come back with a non-zero sample.
    @Test func afterSoundTheNextStretchOfZerosGetsItsRebuildsAgain() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true
        let level = Mutex<Float>(0)
        let src = zeroWatch(hw, host)
        try await src.start { _ in }
        await settle(src)
        let feeder = feedTap(hw, host: host) { level.withLock { $0 } }
        await settle(src, fed: true)
        defer { feeder.cancel() }
        for _ in 0..<12 { host.advance(10); await settle(src, fed: true) }   // 120 s of zeros
        #expect(await src.finishedRebuilds == 3)

        level.withLock { $0 = 0.25 }                             // somebody speaks
        #expect(await soon { (src.health?.nonZeroCallbacks ?? 0) > 0 })
        await settle(src)
        level.withLock { $0 = 0 }
        let fired = await src.statistics().callbacks
        #expect(await soon { (src.health?.callbacks ?? 0) >= fired + 2 })   // the non-zero ones are all drained
        await settle(src)
        host.advance(5.1)
        #expect(await rebuilt(src, 4))                           // zeros again: rebuilt after 5 s as at first
        await src.stop()
    }

    /// A new default output device is the usual moment for a tap to go deaf: zeros after it are rebuilt for even
    /// when the stretch had used its rebuilds.
    @Test func aChangeOfTheOutputDeviceGivesAStretchOfZerosItsRebuildsAgain() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true; hw.outputRoute = "speakers"
        let src = zeroWatch(hw, host)
        try await src.start { _ in }
        await settle(src)
        let feeder = feedTap(hw, host: host) { 0 }
        await settle(src, fed: true)
        defer { feeder.cancel() }
        for _ in 0..<12 { host.advance(10); await settle(src, fed: true) }   // 120 s of zeros
        #expect(await src.finishedRebuilds == 3)
        for _ in 0..<6 { host.advance(10); await settle(src, fed: true) }    // another minute: left alone
        #expect(await src.finishedRebuilds == 3)

        hw.outputRoute = "another-output"
        await settle(src, fed: true)                             // the change is seen
        host.advance(2.1)
        #expect(await rebuilt(src, 4))                           // 2 s of zeros after the change
        await src.stop()
        #expect(creations(hw) == destructions(hw))
    }

    /// Told once per stretch: when sound is heard again the owner learns it, and a later minute of zeros is told again.
    @Test func tellsTheOwnerWhenAudioIsBackAndAgainForALaterStretch() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true
        let level = Mutex<Float>(0)
        let src = zeroWatch(hw, host)
        let told = Seconds()
        src.health?.setNotArrivingObserver { told.add($0 ?? -1) }       // -1: arriving again
        try await src.start { _ in }
        await settle(src)
        let feeder = feedTap(hw, host: host) { level.withLock { $0 } }
        await settle(src, fed: true)
        defer { feeder.cancel() }
        for _ in 0..<70 { host.advance(1); await settle(src, fed: true) }    // 70 s of zeros
        #expect(told.all.count == 1 && (told.all.first ?? 0) >= 60)
        level.withLock { $0 = 0.25 }
        #expect(await soon { told.all.last == -1 })   // heard again
        #expect(told.all.count == 2)
        level.withLock { $0 = 0 }
        let fired = await src.statistics().callbacks
        #expect(await soon { (src.health?.callbacks ?? 0) >= fired + 2 })
        await settle(src)
        for _ in 0..<70 { host.advance(1); await settle(src, fed: true) }    // another 70 s of zeros
        #expect(told.all.count == 3 && (told.all.last ?? 0) >= 60)
        await src.stop()
    }

    @Test func rebuildsWhenCallbacksStopWhileAnotherProcessPlays() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true
        let out = TapChunks()
        let src = source(hw, host)
        try await src.start(onBuffer: out.onBuffer)
        await settle(src)
        hw.fire(frames: 480, hostTime: host.hostTime(atSeconds: 0), sampleTime: 0, value: 0.25)
        await settle(src)                                           // the watchdog saw the callback at 0 s
        host.advance(1.5)
        await settle(src)
        #expect(creations(hw) == 1)                              // 1.5 s without a callback is not a stall yet
        host.advance(0.6)
        #expect(await soon { hw.calls.filter { $0 == "start" }.count == 2 })   // the new IOProc runs
        #expect(creations(hw) == 2)
        // The rebuilt tap delivers; its chunks keep their place on the timeline (host time 10 s).
        for i in 0..<100 {
            hw.fire(frames: 480, hostTime: host.hostTime(atSeconds: 10.0 + Double(i) * 0.01), sampleTime: Double(i * 480), value: 0.25)
        }
        await src.stop()
        let late = try #require(out.all.first { $0.start.seconds >= 5 })
        #expect(abs(late.start.seconds - 10.0) <= 0.02)
        #expect(src.health?.restarts == 1)
        let stats = await src.statistics()
        #expect(stats.callbacks == 101)                          // counted across the rebuild
    }

    @Test func givesUpAndReportsOnceWhenRebuildsDoNotBringCallbacksBack() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true
        let src = source(hw, host) { $0.maxConsecutiveFailures = 3 }
        let failure = FailureMessage()
        src.health?.setFailureObserver { failure.set($0) }
        try await src.start { _ in }
        await settle(src)
        var steps = 0
        while failure.message == nil, steps < 60 { host.advance(3); await settle(src, or: { failure.message != nil }); steps += 1 }
        #expect(failure.message?.contains("3 rebuild(s)") == true)
        #expect(creations(hw) == 4)                              // the start plus three rebuilds
        let after = creations(hw)
        for _ in 0..<5 { host.advance(30); await settle(src) }
        #expect(creations(hw) == after)                          // no more attempts after giving up
        await src.stop()
        #expect(creations(hw) == destructions(hw))
    }

    /// Zeros while another app plays may be plain silence. A rebuild for them that cannot bring the tap up again must
    /// not cost the track: it never counts towards giving up, and the tap is brought up again at a later zero wait.
    @Test func aRebuildForZerosThatLeavesTheTapDownNeverGivesUp() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true
        let src = source(hw, host) { $0.maxConsecutiveFailures = 2 }
        let failure = FailureMessage(), told = Seconds()
        src.health?.setFailureObserver { failure.set($0) }
        src.health?.setNotArrivingObserver { told.add($0 ?? -1) }
        try await src.start { _ in }
        await settle(src)
        let feeder = feedTap(hw, host: host) { 0.25 }
        await settle(src, fed: true)                             // callbacks flow before the clock moves
        feeder.cancel(); await feeder.value
        let zeros = feedTap(hw, host: host) { 0 }
        defer { zeros.cancel() }
        await settle(src, fed: true)
        hw.failOn = "createAggregate"
        // One second at a time while the tap calls back (a bigger jump can pass for a stall, which is budgeted).
        var seconds = 0
        while creations(hw) < 2, seconds < 10 { host.advance(1); await settle(src, fed: true, or: { creations(hw) >= 2 }); seconds += 1 }
        #expect(creations(hw) == 2 && seconds >= 5)              // a zero rebuild tears the tap down; bring-up fails
        for _ in 0..<40 { host.advance(3); await settle(src) }   // two minutes of failed attempts
        #expect(failure.message == nil)                          // far beyond two failures in a row: still no giving up
        #expect(told.all.count == 1 && (told.all.first ?? 0) >= 60)   // …but told once, like zeros that do not end
        let attempts = creations(hw)
        #expect(attempts >= 4)                                   // …and it kept trying (5 s, then 10, 20, 40, 60 s apart)
        #expect(hw.calls.filter { $0 == "start" }.count == 1)

        hw.failOn = nil
        var steps = 0
        while hw.calls.filter({ $0 == "start" }).count < 2, steps < 40 { host.advance(3); await settle(src); steps += 1 }
        #expect(hw.calls.filter { $0 == "start" }.count == 2)    // the tap is up again
        #expect(failure.message == nil)
        await src.stop()
        #expect(creations(hw) == destructions(hw))
    }

    /// The tap that was given up on stays up. Sound on it means the track is recorded after all: the failure is taken
    /// back, and a later stop of the callbacks is handled like the first one.
    @Test func soundOnTheTapThatWasGivenUpOnTakesTheFailureBack() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true
        let src = source(hw, host) { $0.maxConsecutiveFailures = 3 }
        let failure = FailureMessage(), recovered = FailureMessage()
        src.health?.setFailureObserver { failure.set($0) }
        src.health?.setRecoveryObserver { recovered.set("recovered") }
        try await src.start { _ in }
        await settle(src)
        var steps = 0
        while failure.message == nil, steps < 60 { host.advance(3); await settle(src, or: { failure.message != nil }); steps += 1 }
        #expect(failure.message != nil)
        let givenUpAt = creations(hw)

        hw.fire(frames: 480, hostTime: host.hostTime(), sampleTime: 0, value: 0)        // zeros are not sound
        await settle(src)
        #expect(recovered.message == nil)
        hw.fire(frames: 480, hostTime: host.hostTime(), sampleTime: 480, value: 0.25)
        #expect(await soon { recovered.message != nil })
        #expect(creations(hw) == givenUpAt)                      // the tap that delivers is kept

        host.advance(3)                                          // the callbacks stop again while another app plays
        #expect(await soon { creations(hw) > givenUpAt })   // watched again, with a fresh budget
        await src.stop()
        #expect(creations(hw) == destructions(hw))
    }

    /// Paused: a tap that stops calling back is nobody's loss either. No rebuild until the resume.
    @Test func whileTheRecordingIsPausedStoppedCallbacksCauseNoRebuild() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true
        let src = source(hw, host)
        try await src.start { _ in }
        await settle(src)
        hw.fire(frames: 480, hostTime: host.hostTime(), sampleTime: 0, value: 0.25)
        await settle(src)
        src.health?.setPaused(true)
        await settle(src)
        for _ in 0..<20 { host.advance(10); await settle(src) }   // 200 s without a callback while paused
        #expect(await src.finishedRebuilds == 0 && creations(hw) == 1)
        src.health?.setPaused(false)
        await settle(src)
        #expect(creations(hw) == 1)                               // the wait starts over at the resume
        host.advance(3)
        #expect(await soon { creations(hw) == 2 })      // resumed: the stall is acted on
        await src.stop()
        #expect(creations(hw) == destructions(hw))
    }

    @Test func stopDuringARebuildTearsDownWhatTheRebuildBroughtUp() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = true
        let src = zeroWatch(hw, host)
        try await src.start { _ in }
        await settle(src)
        let feeder = feedTap(hw, host: host) { 0 }
        await settle(src, fed: true)                             // callbacks flow before the clock moves
        hw.startDelay = .milliseconds(300)                       // the rebuild's bring-up takes a while
        host.advance(5.1)
        #expect(await soon { creations(hw) == 2 })
        await src.stop()                                         // lands while `start` of the new tap is blocked
        feeder.cancel(); await feeder.value
        let settled = creations(hw)
        try await Task.sleep(for: .milliseconds(500))
        #expect(creations(hw) == settled)                        // nothing comes up after the stop
        #expect(creations(hw) == destructions(hw))
        #expect(hw.calls.suffix(1) == ["destroyTap"])
    }

    @Test func countsSuspectSecondsOnlyWhileAnotherProcessPlays() async throws {
        let host = FakeHostClock(); let hw = FakeTapHardware(); hw.othersPlaying = false
        let clock = MeetingClock.fake(host)
        let src = ProcessTapSource(clock: clock, hardware: hw, policy: tapRecoveryTestPolicy)
        try await src.start { _ in }
        await settle(src)
        let feeder = feedTap(hw, host: host) { 0 }
        await settle(src, fed: true)                             // callbacks flow before the clock moves
        for _ in 0..<20 { host.advance(1); await settle(src, fed: true) }   // 20 s of zeros, nobody plays
        hw.othersPlaying = true
        await settle(src)
        for _ in 0..<20 { host.advance(1); await settle(src, fed: true) }   // 20 s of zeros while playing
        feeder.cancel(); await feeder.value
        let end = clock.now().seconds
        await src.stop()
        let health = try #require(src.health)
        let s = SourceHealth.summary(track: .system, sources: [health], endSeconds: end)
        #expect(s.zeroSeconds >= 35)
        let suspect = try #require(s.suspectZeroSeconds)
        #expect(suspect >= 15 && suspect <= 21)                  // the second 20 s, not the first
        #expect((s.suspectNoCallbackSeconds ?? -1) >= 0 && (s.suspectNoCallbackSeconds ?? 99) <= 2)
        #expect(s.droppedFrames == 0)
    }
}
