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
                        stopTimeout: Duration = .seconds(5), inputHold: any MicrophoneInputHolding = NoMicrophoneInputHold(),
                        displayStartLimit: Duration = .seconds(600)) -> MicrophoneSource {
        MicrophoneSource(deviceUID: deviceUID, clock: .fake(), permission: FakeMicrophonePermission(.authorized), engine: engine,
                         lookup: FakeDeviceLookup(devices: ["MIC:input": 77]), stopTimeout: stopTimeout, policy: micRecoveryTestPolicy,
                         inputHold: inputHold, displayHold: display, displayStartLimit: displayStartLimit, now: time.now)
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

    enum StartFailure: CaseIterable { case prepare, format, start }

    @Test(arguments: StartFailure.allCases) func aFailedStartReleasesTheHold(_ failure: StartFailure) async {
        let engine = FakeMicrophoneEngine()
        switch failure {
        case .prepare: engine.failPrepare(1, with: AudioSourceError.unsupportedFormat)
        case .format: engine.format = InputFormat(sampleRate: 0, channels: 0)
        case .start: engine.failStart(with: AudioSourceError.unsupportedFormat)
        }
        let display = FakeDisplayAwakeHold()
        let src = source(engine, display)
        await #expect(throws: AudioSourceError.unsupportedFormat) { try await src.start { _ in } }
        #expect(display.takenCount == 1)
        #expect(!display.isHeld)
    }

    /// The default input changes while the rebuild still waits for the Bluetooth input: what counts is the input at
    /// the opening.
    @Test func asksWhichInputItIsWhenTheEngineOpensIt() async throws {
        let engine = FakeMicrophoneEngine(), display = FakeDisplayAwakeHold(builtIn: false)
        let src = source(engine, display, inputHold: InputHoldWithHook { display.builtIn = true })
        try await src.start { _ in }
        #expect(!display.isHeld)
        engine.needsRebuild = true
        #expect(await reach(time, src) { engine.startCount == 2 })
        #expect(display.isHeld)
        await src.stop()
    }

    /// Core Audio hangs for longer than the timeout in the middle of a rebuild: the recording goes on, so the hold stays.
    @Test func aRebuildThatTimesOutKeepsTheHold() async throws {
        let engine = FakeMicrophoneEngine(), display = FakeDisplayAwakeHold()
        let src = source(engine, display, stopTimeout: .milliseconds(50))
        try await src.start { _ in }
        display.followHold.hold()
        engine.needsRebuild = true
        #expect(await reach(time, src) { await src.rebuildCount == 1 })
        #expect(await reach(time, src) { await !src.isRebuilding })
        display.followHold.release()
        #expect(await eventuallyTrue { display.devices.count >= 2 })   // the late answer
        #expect(display.isHeld)
        #expect(display.droppedCount == 0)
        await src.stop()
        #expect(!display.isHeld)
    }

    /// … and when the recording was stopped meanwhile, the late answer takes nothing.
    @Test func anAnswerAfterTheStopTakesNothing() async throws {
        let engine = FakeMicrophoneEngine(), display = FakeDisplayAwakeHold()
        let src = source(engine, display, stopTimeout: .milliseconds(50))
        try await src.start { _ in }
        display.followHold.hold()
        engine.needsRebuild = true
        #expect(await reach(time, src) { display.followHold.waiting > 0 })   // the rebuild is at the opening
        await src.stop()
        #expect(!display.isHeld)
        display.followHold.release()
        #expect(await eventuallyTrue { display.devices.count == 2 })
        #expect(!display.isHeld)
        #expect(display.takenCount == 1)
    }

    /// The start hangs in Core Audio: a stop lets go without waiting for it.
    @Test func aStopDuringAStartThatHangsReleasesTheHold() async throws {
        let engine = FakeMicrophoneEngine(), display = FakeDisplayAwakeHold()
        let src = source(engine, display)
        display.followHold.hold()
        let start = Task { try await src.start { _ in } }
        #expect(await eventuallyTrue { display.followHold.waiting > 0 })
        await src.stop()
        display.followHold.release()
        try await start.value
        #expect(!display.isHeld)
        #expect(display.takenCount == 0)
    }

    /// `RecordingSession` cannot stop a microphone whose start has not returned, so the source lets go by itself.
    @Test func aStartThatHangsLetsGoByItselfAndHoldsAgainWhenItReturns() async throws {
        let engine = FakeMicrophoneEngine(), display = FakeDisplayAwakeHold()
        let src = source(engine, display, displayStartLimit: .milliseconds(50))
        engine.startHold.hold()
        let start = Task { try await src.start { _ in } }
        #expect(await eventuallyTrue { display.droppedCount == 1 })
        #expect(!display.isHeld)
        #expect(engine.startHold.waiting == 1)   // it still hangs
        engine.startHold.release()
        try await start.value
        #expect(display.isHeld)
        await src.stop()
        #expect(!display.isHeld)
    }

    /// A source that starts again after a failure holds again.
    @Test func holdsAgainInASecondStart() async throws {
        let engine = FakeMicrophoneEngine(); engine.failPrepare(1, with: AudioSourceError.unsupportedFormat)
        let display = FakeDisplayAwakeHold()
        let src = source(engine, display)
        await #expect(throws: AudioSourceError.unsupportedFormat) { try await src.start { _ in } }
        try await src.start { _ in }
        #expect(display.isHeld)
        await src.stop()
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
        let heldAtEngineStop = Mutex(false)
        let engine = FakeMicrophoneEngine(), display = FakeDisplayAwakeHold()
        let src = source(engine, display, stopTimeout: .milliseconds(50))
        try await src.start { _ in }
        engine.stopHold.hold()
        engine.onStop = { [display] in if display.isHeld { heldAtEngineStop.withLock { $0 = true } } }
        await src.stop()
        #expect(await src.lastStopTimedOut)
        #expect(!display.isHeld)
        #expect(!heldAtEngineStop.withLock { $0 })   // let go before the engine's stop, not after it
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

/// Does nothing but run `hook` in `isHolding`, which a rebuild asks after it looked up the device and before it opens it.
private struct InputHoldWithHook: MicrophoneInputHolding {
    let hook: @Sendable () -> Void
    func hold(deviceID: AudioDeviceID?) -> Bool { false }
    func isHolding(deviceID: AudioDeviceID?) -> Bool { hook(); return false }
    func isSteady(for duration: Duration) -> Bool { true }
    func release() {}
}

/// A display that is never touched: `wakeDisplay` turns only this one on.
private final class FakeScreen: Sendable {
    private let state: Mutex<(asleep: Bool, wakes: Int)>
    init(asleep: Bool) { state = Mutex((asleep, 0)) }
    var asleep: Bool {
        get { state.withLock { $0.asleep } }
        set { state.withLock { $0.asleep = newValue } }
    }
    var wakes: Int { state.withLock { $0.wakes } }
    func hold(isBuiltIn: @escaping @Sendable (AudioDeviceID?) -> Bool) -> BuiltInMicrophoneDisplayHold {
        BuiltInMicrophoneDisplayHold(isBuiltIn: isBuiltIn, displayIsAsleep: { self.asleep },
                                     wakeDisplay: { self.state.withLock { $0 = (false, $0.wakes + 1) } })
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
        let hold = BuiltInMicrophoneDisplayHold(isBuiltIn: { $0 == 1 }, displayIsAsleep: { false }, wakeDisplay: {})
        hold.follow(deviceID: 1)   // no recording
        #expect(listed() == 0)
        hold.begin()
        #expect(listed() == 0)
        hold.follow(deviceID: 1)
        hold.follow(deviceID: 1)
        #expect(listed() == 1)
        hold.follow(deviceID: 2)   // another microphone
        #expect(listed() == 0)
        hold.follow(deviceID: 1)
        #expect(listed() == 1)
        hold.end()
        hold.end()
        #expect(listed() == 0)
        hold.follow(deviceID: 1)   // an answer that comes after the recording
        #expect(listed() == 0)
    }

    @Test func dropsTheAssertionWithTheObject() {
        var hold: BuiltInMicrophoneDisplayHold? = BuiltInMicrophoneDisplayHold(isBuiltIn: { _ in true }, displayIsAsleep: { false }, wakeDisplay: {})
        hold?.begin()
        hold?.follow(deviceID: nil)
        #expect(listed() == 1)
        hold = nil
        #expect(listed() == 0)
    }

    /// A display that is off is turned on when the built-in microphone becomes the input: at the start of a recording,
    /// and when the input changes to it. Not again while it stays the input: someone may have turned the display off.
    @Test func turnsOnADisplayThatIsOffWhenTheBuiltInMicrophoneBecomesTheInput() {
        let screen = FakeScreen(asleep: true)
        let hold = screen.hold(isBuiltIn: { $0 == 1 })
        hold.follow(deviceID: 1)   // no recording
        hold.begin()
        hold.follow(deviceID: 2)   // another microphone works with the display off
        #expect(screen.wakes == 0)
        hold.follow(deviceID: 1)   // the headset went away, the Mac's own microphone takes over
        #expect(screen.wakes == 1)
        screen.asleep = true       // turned off by hand; then a rebuild on the same microphone
        hold.follow(deviceID: 1)
        #expect(screen.wakes == 1)
        hold.follow(deviceID: 2)
        hold.follow(deviceID: 1)
        #expect(screen.wakes == 2)
        screen.asleep = true
        hold.end()
        hold.begin()
        hold.follow(deviceID: 1)   // the next recording
        #expect(screen.wakes == 3)
        screen.asleep = true
        hold.end()
        hold.follow(deviceID: 1)   // an answer that comes after the recording
        #expect(screen.wakes == 3)
    }

    @Test func leavesADisplayThatIsOnAlone() {
        let screen = FakeScreen(asleep: false)
        let hold = screen.hold(isBuiltIn: { _ in true })
        hold.begin()
        hold.follow(deviceID: nil)
        #expect(screen.wakes == 0)
        hold.end()
    }

    /// Through the microphone source: on, and kept on, before the engine opens the microphone; at the start of a
    /// recording, and when the default input changes from a headset to the built-in microphone with the display off.
    @Test(arguments: [true, false]) func theDisplayIsOnBeforeTheEngineOpensTheBuiltInMicrophone(_ atTheStart: Bool) async throws {
        let time = StepClock(), screen = FakeScreen(asleep: true), builtIn = Mutex(atTheStart)
        let engine = FakeMicrophoneEngine(), asleepAtStart = Mutex<[Bool]>([])
        engine.onStart = { asleepAtStart.withLock { $0.append(screen.asleep) } }
        let src = MicrophoneSource(deviceUID: nil, clock: .fake(), permission: FakeMicrophonePermission(.authorized), engine: engine,
                                   lookup: FakeDeviceLookup(devices: [:]), policy: micRecoveryTestPolicy,
                                   displayHold: screen.hold(isBuiltIn: { _ in builtIn.withLock { $0 } }), now: time.now)
        try await src.start { _ in }
        if !atTheStart {
            builtIn.withLock { $0 = true }
            engine.needsRebuild = true
            #expect(await reach(time, src) { engine.startCount == 2 })
        }
        #expect(asleepAtStart.withLock { $0 } == (atTheStart ? [false] : [true, false]))
        #expect(screen.wakes == 1)
        await src.stop()
    }

    /// Only the Mac's own microphone; values of real devices in docs/superpowers/research/2026-10-24-spike-results.md.
    @Test(arguments: [
        (DeviceTransport.builtin, "BuiltInMicrophoneDevice", UInt32(0x696D_6963), true),    // 'imic'
        (.builtin, "BuiltInMicrophoneDevice", nil, true),
        (.builtin, "BuiltInHeadphoneInputDevice", 0x656D_6963, false),                      // the headphone jack, 'emic'
        (.builtin, "BuiltInHeadphoneInputDevice", nil, false),
        (.builtin, "Other", 0x656D_6963, false),
        (.builtin, "Other", 0x6C69_6E65, false),                                            // 'line'
        (.bluetooth, "00-00-00-00-00-00:input", nil, false),
        (.usb, "usb", nil, false),
        (.aggregate, "aggregate", nil, false),
        (.unknown, nil, nil, false),
    ] as [(DeviceTransport, String?, UInt32?, Bool)])
    func tellsTheBuiltInMicrophoneFromTheHeadphoneJack(_ transport: DeviceTransport, _ uid: String?, _ source: UInt32?, _ expected: Bool) {
        #expect(BuiltInMicrophoneDisplayHold.isBuiltInMicrophone(transport: transport, uid: uid, dataSource: source) == expected)
    }
}
