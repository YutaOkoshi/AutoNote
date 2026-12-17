import Testing
import Foundation
import CoreAudio
import IOKit.pwr_mgt
import Synchronization
@testable import AutoNoteCore
import AutoNoteTestSupport

/// The display stays awake while the built-in microphone records, and only then.
@Suite struct MicrophoneSourceDisplayHoldTests {
    private let time = StepClock()

    private func source(_ engine: FakeMicrophoneEngine, _ display: FakeDisplayAwakeHold, deviceUID: String? = nil,
                        stopTimeout: Duration = .seconds(5)) -> MicrophoneSource {
        MicrophoneSource(deviceUID: deviceUID, clock: .fake(), permission: FakeMicrophonePermission(.authorized), engine: engine,
                         lookup: FakeDeviceLookup(devices: ["MIC:input": 77]), stopTimeout: stopTimeout, policy: micRecoveryTestPolicy,
                         displayHold: display, now: time.now)
    }

    @Test func holdsFromBeforeTheEngineStartsUntilStop() async throws {
        let engine = FakeMicrophoneEngine(), display = FakeDisplayAwakeHold()
        let src = source(engine, display, deviceUID: "MIC:input")
        #expect(!display.isHeld)
        try await src.start { _ in }
        #expect(display.isHeld)
        #expect(display.devices == [77])
        await src.stop()
        #expect(!display.isHeld)
        #expect(display.takenCount == 1 && display.droppedCount == 1)
    }

    @Test func holdsNothingForAnotherMicrophone() async throws {
        let engine = FakeMicrophoneEngine(), display = FakeDisplayAwakeHold(builtIn: false)
        let src = source(engine, display)
        try await src.start { _ in }
        #expect(display.devices == [nil])   // asked, about the default input
        #expect(!display.isHeld)
        await src.stop()
        #expect(display.takenCount == 0)
    }

    /// Let go between the engine's stop and its start, an idle display would go to sleep in that moment, and the
    /// microphone would be opened again without sound.
    @Test func keepsTheHoldThroughARebuild() async throws {
        let engine = FakeMicrophoneEngine(); engine.stopItselfOnStarts = 1
        let display = FakeDisplayAwakeHold()
        let src = source(engine, display)
        try await src.start { _ in }
        #expect(await reach(time, src) { engine.startCount == 2 && engine.isRunning })
        #expect(display.isHeld)
        #expect(display.takenCount == 1 && display.droppedCount == 0)
        await src.stop()
        #expect(!display.isHeld)
    }

    @Test func followsTheDefaultInputToAnotherMicrophoneAndBack() async throws {
        let engine = FakeMicrophoneEngine(), display = FakeDisplayAwakeHold()
        let src = source(engine, display)
        try await src.start { _ in }
        display.builtIn = false; engine.needsRebuild = true
        #expect(await reach(time, src) { engine.startCount == 2 })
        #expect(!display.isHeld)
        display.builtIn = true; engine.needsRebuild = true
        #expect(await reach(time, src) { engine.startCount == 3 })
        #expect(display.isHeld)
        await src.stop()
        #expect(!display.isHeld)
    }

    @Test func aFailedStartReleasesTheHold() async {
        let engine = FakeMicrophoneEngine(); engine.failPrepare(1, with: AudioSourceError.unsupportedFormat)
        let display = FakeDisplayAwakeHold()
        let src = source(engine, display)
        await #expect(throws: AudioSourceError.unsupportedFormat) { try await src.start { _ in } }
        #expect(display.takenCount == 1)
        #expect(!display.isHeld)
    }

    @Test func givingUpReleasesTheHold() async throws {
        let engine = FakeMicrophoneEngine(); engine.stopItselfOnStarts = 1_000
        let display = FakeDisplayAwakeHold()
        let src = source(engine, display)
        let failure = FailureMessage()
        src.health?.setFailureObserver { failure.set($0) }
        try await src.start { _ in }
        #expect(await reach(time, src) { failure.message != nil })
        #expect(!display.isHeld)
        await src.stop()
    }

    @Test func aStopThatHangsInTheEngineStillReleasesTheHold() async throws {
        let engine = FakeMicrophoneEngine(), display = FakeDisplayAwakeHold()
        let src = source(engine, display, stopTimeout: .milliseconds(50))
        try await src.start { _ in }
        engine.stopHold.hold()
        await src.stop()
        #expect(await src.lastStopTimedOut)
        #expect(!display.isHeld)
        engine.stopHold.release()
    }

    @Test func droppingARunningSourceReleasesTheHold() async throws {
        let engine = FakeMicrophoneEngine(), display = FakeDisplayAwakeHold()
        var src: MicrophoneSource? = source(engine, display)
        try await src?.start { _ in }
        #expect(display.isHeld)
        src = nil
        #expect(await eventuallyTrue { !display.isHeld })
    }

    @Test func theLiveFactoryUsesTheRealHold() {
        let mic = LiveAudioSourceFactory().makeMicrophoneSource(deviceUID: nil, clock: .fake()) as? MicrophoneSource
        #expect(mic?.displayHold is BuiltInMicrophoneDisplayHold)
    }
}

/// The real power assertion, as macOS lists it for this process. No microphone is opened.
@Suite(.serialized) struct BuiltInMicrophoneDisplayHoldTests {
    /// This process's display assertions with AutoNote's name.
    private func listed() -> Int {
        var all: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&all) == kIOReturnSuccess,
              let byProcess = all?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return -1 }
        return (byProcess[NSNumber(value: getpid())] ?? []).filter {
            $0[kIOPMAssertionNameKey] as? String == BuiltInMicrophoneDisplayHold.assertionName
                && $0[kIOPMAssertionTypeKey] as? String == kIOPMAssertionTypePreventUserIdleDisplaySleep
        }.count
    }

    @Test func takesOneAssertionForTheBuiltInMicrophoneAndDropsIt() {
        let hold = BuiltInMicrophoneDisplayHold(isBuiltIn: { $0 == 1 })
        #expect(listed() == 0)
        #expect(hold.hold(deviceID: 1))
        #expect(hold.hold(deviceID: 1))
        #expect(listed() == 1)
        #expect(!hold.hold(deviceID: 2))   // another microphone
        #expect(listed() == 0)
        #expect(hold.hold(deviceID: 1))
        hold.release()
        hold.release()
        #expect(listed() == 0)
    }

    @Test func dropsTheAssertionWithTheObject() {
        var hold: BuiltInMicrophoneDisplayHold? = BuiltInMicrophoneDisplayHold(isBuiltIn: { _ in true })
        #expect(hold?.hold(deviceID: nil) == true)
        #expect(listed() == 1)
        hold = nil
        #expect(listed() == 0)
    }
}
