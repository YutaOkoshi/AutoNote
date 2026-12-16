import Foundation
import CoreAudio
import Synchronization
import os

public struct SourceStatistics: Sendable, Equatable {
    public var callbacks: Int
    public var frames: Int
    public var droppedFrames: Int

    public init(callbacks: Int, frames: Int, droppedFrames: Int) {
        self.callbacks = callbacks; self.frames = frames; self.droppedFrames = droppedFrames
    }
}

/// When `ProcessTapSource` rebuilds its tap while recording. `checkInterval` is wall time; every other time is seconds
/// on the meeting timeline (`MeetingClock`), so tests move a fake clock instead of waiting.
public struct SystemTapRecoveryPolicy: Sendable, Equatable {
    /// How often the source looks at the callback count, the samples and the other processes.
    public var checkInterval: Duration
    /// Another process plays audio but no callback arrived for this long (also right after a rebuild): stalled.
    public var stallTimeout: Double
    /// Wait before the first retry of a stall rebuild that brought no callback; doubled per further failure.
    public var retryDelay: Double
    /// Stall rebuilds in a row that bring no callback before the source gives up (reported as a source failure).
    public var maxConsecutiveFailures: Int
    /// Stall rebuilds per recording before the source gives up…
    public var maxRebuilds: Int
    /// …unless callbacks flowed this long without another rebuild, which gives the budget back.
    public var rebuildBudgetReset: Double
    /// Another process plays audio but every sample was exactly zero for this long: rebuild. These rebuilds never
    /// end the source (the zeros may be an app playing digital silence); the wait doubles per rebuild…
    public var zeroTimeout: Double
    /// …up to this, and goes back to `zeroTimeout` once a non-zero sample arrives.
    public var zeroRetryMax: Double
    /// Rebuilds one stretch of zeros gets. Zeros that outlast them are taken as silence (an app that keeps its output
    /// open and plays nothing): no more rebuilds until a non-zero sample arrives or the default output device changes.
    public var maxZeroRebuilds: Int
    /// After the default output device changed, zeros for only this long are enough for one rebuild.
    public var zeroTimeoutAfterRouteChange: Double
    /// How long after the change the shorter wait applies. Sound that goes on arriving keeps the zeros short, so
    /// nothing is rebuilt; the window only ends the special case.
    public var routeChangeWindow: Double
    /// Zeros for this long despite a rebuild: the owner is told once (`SourceHealth.setNotArrivingObserver`).
    public var notArrivingAfter: Double
    /// The tap has not called back for this long, and for this long another process has been running a microphone: its
    /// start may be waiting behind the tap (logged, nothing more).
    public var inputWatchAfter: Double
    /// The least time between two rebuilds because the tap's delivered format changed, and what it grows to while the
    /// format keeps changing.
    public var formatRebuildInterval: Double
    public var formatRebuildMax: Double
    /// How long one look waits for the answer about other processes; no answer counts as "nobody plays".
    public var probeTimeout: Duration

    public init(checkInterval: Duration = .milliseconds(250), stallTimeout: Double = 2, retryDelay: Double = 0.5,
                maxConsecutiveFailures: Int = 5, maxRebuilds: Int = 30, rebuildBudgetReset: Double = 60,
                zeroTimeout: Double = 5, zeroRetryMax: Double = 60, maxZeroRebuilds: Int = 3,
                zeroTimeoutAfterRouteChange: Double = 2,
                routeChangeWindow: Double = 10, notArrivingAfter: Double = 60, inputWatchAfter: Double = 5, formatRebuildInterval: Double = 2, formatRebuildMax: Double = 10,
                probeTimeout: Duration = .seconds(1)) {
        self.checkInterval = checkInterval; self.stallTimeout = stallTimeout; self.retryDelay = retryDelay
        self.maxConsecutiveFailures = maxConsecutiveFailures; self.maxRebuilds = maxRebuilds
        self.rebuildBudgetReset = rebuildBudgetReset; self.zeroTimeout = zeroTimeout; self.zeroRetryMax = zeroRetryMax
        self.maxZeroRebuilds = maxZeroRebuilds
        self.zeroTimeoutAfterRouteChange = zeroTimeoutAfterRouteChange; self.routeChangeWindow = routeChangeWindow
        self.notArrivingAfter = notArrivingAfter; self.inputWatchAfter = inputWatchAfter
        self.formatRebuildInterval = formatRebuildInterval; self.formatRebuildMax = formatRebuildMax; self.probeTimeout = probeTimeout
    }

    public static let standard = SystemTapRecoveryPolicy()
}

/// How the log lines begin that `AudioSummary` reads back: one wording for the writer and the reader.
enum SystemTapLog {
    static let created = "system tap and aggregate created"
    static let autoStartOff = "auto-start: off"
    static let firstCallback = "system tap: first callback"
    static let callingBackAgain = "system tap: calling back again"
    static let destroyed = "system tap and aggregate destroyed"
    static let destroyedFromTheSide = "system tap destroyed from the side"
    static let startHung = "the tap's start did not come back"
    static let gaveUp = "system tap gave up"
    static let othersWaiting = "WARN another process has been running input"
    static let notCalledBackFor = "this tap has not called back for "
}

/// IOProc counters; written only from the audio callback, read from anywhere.
private final class IOCounters: Sendable {
    let callbacks = Atomic<Int>(0)
    let frames = Atomic<Int>(0)
}

/// System audio (all processes except `excludeBundleIDs`) via a Core Audio process tap and a private aggregate device.
///
/// Permission first: without it no tap is created (`start` throws `.systemAudioPermission`).
/// - Undetermined: a tap's `AudioDeviceStart` waits ~90 s inside the audio server while the dialog is unanswered, and
///   its teardown for minutes (measured, spike item 3). So `start` asks through TCC instead and waits for the answer
///   at most `startTimeout`; that wait touches no audio.
/// - Denied: the app is not to record system audio, so it asks the audio server for nothing and says so. (What a
///   tap delivers under a denial was not settled in the spikes; nothing here depends on it.)
///
/// Every hardware call runs on a dedicated serial queue so neither the actor's executor nor the main thread blocks.
/// The waits are bounded: `start` waits at most `startTimeout` for the permission's answer and then at most
/// `startTimeout` for the bring-up (`.timedOut(call: "AudioDeviceStart")`); `stop` gives up after `stopTimeout`.
/// When a wait gives up, what was made so far is destroyed at once from queues of its own, without the call that hangs: a
/// tap left behind can hold up the microphone of every other app. (Destroying the aggregate alone takes its IO off the
/// audio server within milliseconds, without `AudioDeviceStop`; measured on macOS 27.3. A process that dies, killed
/// too, has its private tap removed by the system; measured as well.)
///
/// Recovery: a tap can keep calling back with nothing but zeros, or stop calling back, while other apps play audio
/// (seen on a real Mac: a whole meeting of exact zeros, and the app said nothing). Zeros alone prove nothing, though:
/// with nobody playing, a tap delivers zeros (it runs from the start, see `aggregateDescription`). So while running the
/// source asks a few times a second whether another process plays audio (`TapHardware.otherProcessIsPlayingAudio`)
/// and rebuilds — tear down, bring up, new ring and drain — only then:
/// - no callback for `stallTimeout`: rebuild with back-off, and after `maxConsecutiveFailures` in a row (or
///   `maxRebuilds`) stop rebuilding and report through `health` (`MicrophoneRecoveryPolicy`'s budget);
/// - only zeros for `zeroTimeout` (`zeroTimeoutAfterRouteChange` right after the default output device changed):
///   rebuild, wait twice as long before the next one (up to `zeroRetryMax`), at most `maxZeroRebuilds` times per
///   stretch of zeros. Zeros that outlast them are taken as silence: the tap stays up and is left alone until a
///   non-zero sample arrives or the default output device changes. (A meeting app plays exact zeros from the moment
///   it joins until somebody speaks; every rebuild makes the audio server tear down and create a device while that
///   app opens its own.) These rebuilds never end the source, not even when one leaves the tap down (it is then
///   brought up again at the next wait, whatever the count).
/// Neither while the recording is paused (`SourceHealth.setPaused`).
///
/// Format: samples are read in the format the aggregate's input stream has, not the tap's own. (Other recorders report
/// that the two can differ on a Bluetooth call profile, and the audio then comes out at the wrong speed; not seen
/// here.) When it changes under a running tap the tap is rebuilt for the new one, whoever plays.
/// Chunks keep their host-time stamps, so a rebuild's gap is silence on the track's timeline, not a shift.
public actor ProcessTapSource: AudioSource {
    public static let aggregateUIDPrefix = "com.yutaokoshi.autonote.tap."

    public nonisolated let track: Track = .system
    /// Counted by the drain and the watchdog: tells "callbacks stopped" from "zeros kept arriving", and both from
    /// plain silence (nobody was playing).
    public nonisolated var health: SourceHealth? { counts }
    private nonisolated let counts = SourceHealth()

    /// The Core Audio objects of one bring-up, from the moment each exists. Whoever destroys one takes it out first,
    /// so each is destroyed once, whether by the teardown or by `release` from the side.
    private final class Objects: Sendable {
        private struct State: @unchecked Sendable {   // AudioDeviceIOProcID is a C function pointer
            var tap: AudioObjectID?
            var aggregate: AudioObjectID?
            var proc: AudioDeviceIOProcID?
            var givenUp = false
        }
        private let state = Mutex(State())

        var aggregate: AudioObjectID? { state.withLock { $0.aggregate } }

        func add(tap: AudioObjectID) { state.withLock { $0.tap = tap } }
        func add(aggregate: AudioObjectID) { state.withLock { $0.aggregate = aggregate } }
        func add(proc: AudioDeviceIOProcID) { state.withLock { $0.proc = proc } }

        /// Throws once the waiting side gave up: a bring-up that is late makes nothing more.
        func checkStillWanted() throws {
            if state.withLock({ $0.givenUp }) { throw AudioSourceError.timedOut(call: "AudioDeviceStart") }
        }

        func giveUp() { state.withLock { $0.givenUp = true } }

        /// stop (when `started`) → destroyIOProc, while the aggregate they belong to is still there.
        func stopIO(_ hw: any TapHardware, started: Bool) {
            let io = state.withLock { s -> State? in s.proc == nil || s.aggregate == nil ? nil : s }
            guard let io, let aggregate = io.aggregate, let proc = io.proc else { return }
            if started { logFailure { try hw.stop(aggregate, proc) } }
            // The stop may have hung for long enough that the aggregate is gone, and the IOProc with it.
            guard state.withLock({ s in defer { s.proc = nil }; return s.aggregate != nil }) else { return }
            logFailure { try hw.destroyIOProc(aggregate, proc) }
        }

        /// destroyAggregate → destroyTap, each if still there; every step runs even if an earlier one fails.
        /// False when there was nothing left.
        @discardableResult
        func destroyDevices(_ hw: any TapHardware) -> Bool {
            let aggregate = destroyAggregate(hw), tap = destroyTap(hw)
            return aggregate || tap
        }

        func destroyAggregate(_ hw: any TapHardware) -> Bool {
            guard let aggregate = state.withLock({ s in defer { s.aggregate = nil }; return s.aggregate }) else { return false }
            logFailure { try hw.destroyAggregate(aggregate) }
            return true
        }

        func destroyTap(_ hw: any TapHardware) -> Bool {
            guard let tap = state.withLock({ s in defer { s.tap = nil }; return s.tap }) else { return false }
            logFailure { try hw.destroyTap(tap) }
            return true
        }
    }

    private struct BringUp: Sendable {
        var objects: Objects
        var ring: AudioRingBuffer
        var format: AudioStreamBasicDescription
    }

    private enum State {
        case idle
        case starting
        case running
    }

    /// Everything one bring-up made; replaced by a rebuild.
    private struct Pipeline {
        var objects: Objects
        var ring: AudioRingBuffer
        var drain: Task<Void, Never>
        var format: AudioStreamBasicDescription
    }

    private static let logger = AudioLog(category: "ProcessTapSource")

    private let clock: MeetingClock
    private let hardware: any TapHardware
    private let permission: any SystemAudioPermissionChecking
    private let excludeBundleIDs: [String]
    private let layout: AggregateLayout
    private let stopTimeout: Duration
    private let startTimeout: Duration
    private let policy: SystemTapRecoveryPolicy
    private let controlQueue = DispatchQueue(label: "com.yutaokoshi.autonote.tap.control", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "com.yutaokoshi.autonote.tap.io", qos: .userInteractive)
    /// Where an aggregate and its tap are let go of while a call that hangs holds `controlQueue`: one queue each, so
    /// that an aggregate that cannot be destroyed does not keep the tap.
    private let aggregateReleaseQueue = DispatchQueue(label: "com.yutaokoshi.autonote.tap.release-aggregate", qos: .userInitiated)
    private let tapReleaseQueue = DispatchQueue(label: "com.yutaokoshi.autonote.tap.release", qos: .userInitiated)
    /// The "does another process play audio" reads; apart from `controlQueue`, which a teardown can block for long.
    private let probeQueue = DispatchQueue(label: "com.yutaokoshi.autonote.tap.probe", qos: .utility)
    /// What only this version asks on top (the format of the tap's own aggregate, who runs a microphone): apart, so
    /// that a read that hangs does not take the answer about who plays with it.
    private let extraProbeQueue = DispatchQueue(label: "com.yutaokoshi.autonote.tap.probe-extra", qos: .utility)

    private var state: State = .idle
    private var stopRequestedWhileStarting = false
    private var counters = IOCounters()
    /// Dropped frames of the rings already let go (rebuilds, the stop).
    private var retiredDropped = 0

    // While running. Times are seconds on the meeting timeline.
    private var pipeline: Pipeline?
    private var onBuffer: (@Sendable (AudioChunk) -> Void)?
    private var watchdog: Task<Void, Never>?
    private var rebuildTask: Task<Void, Never>?
    private var lastRecords = 0
    private var lastCallbackAt = 0.0
    private var lastNonZeroCallbacks = 0
    private var lastNonZeroAt = 0.0
    /// Since when another process has been playing without a break; nil while nobody plays.
    private var othersPlayingSince: Double?
    /// When the current pipeline came up: nothing is expected from it before.
    private var pipelineSince = 0.0
    private var rebuilds = 0
    private var consecutiveFailures = 0
    /// Stall rebuilds counted against `maxRebuilds`; back to 0 after `rebuildBudgetReset` of flowing callbacks.
    private var rebuildsInBudget = 0
    private var healthySince: Double?
    private var nextStallRebuildAt = 0.0
    /// The wait between two rebuilds for the format; doubles each time (up to `formatRebuildMax`), and starts over once the
    /// format has held for `rebuildBudgetReset`. `formatRetryWait`: the wait after one that failed.
    private var formatWait = 0.0
    private var formatRetryWait = 0.0
    private var nextFormatRebuildAt = 0.0
    /// The wait before the next zero rebuild, and how many the current stretch of zeros has had.
    private var zeroWait = 0.0
    private var nextZeroRebuildAt = 0.0
    private var zeroRebuildsInStretch = 0
    /// Rebuilds for zeros since the last non-zero sample or change of the default output device, against
    /// `maxZeroRebuilds`.
    private var zeroRebuildsUsed = 0
    /// The default output device as last seen, and when it was seen to change (until a rebuild or a non-zero sample).
    private var lastRoute: String?
    private var routeChangedAt: Double?
    /// Whether the current pipeline has called back yet (for the log).
    private var calledBack = false
    /// Since when another process has been running a microphone while the tap did not call back; `inputWatchSaid`: the
    /// log has it already.
    private var inputWaitingSince: Double?
    private var inputWatchSaid = false
    /// The log says this tap stopped calling back, and not yet that it does again.
    private var saidNotCallingBack = false
    private(set) var inputWatchWarnings = 0
    /// The tap is down because a rebuild of a tap that was delivering could not bring it up again: `.zeros` or
    /// `.format`, what that rebuild was for.
    private var downAfter: RebuildCause?
    private var gaveUp = false

    public init(clock: MeetingClock, hardware: any TapHardware = CoreAudioTapHardware(),
                permission: any SystemAudioPermissionChecking = UncheckedSystemAudioPermission(),
                excludeBundleIDs: [String] = [Bundle.main.bundleIdentifier].compactMap { $0 },
                layout: AggregateLayout = .tapOnly, stopTimeout: Duration = .seconds(5),
                startTimeout: Duration = .seconds(10), policy: SystemTapRecoveryPolicy = .standard) {
        self.clock = clock; self.hardware = hardware; self.permission = permission; self.excludeBundleIDs = excludeBundleIDs
        self.layout = layout; self.stopTimeout = stopTimeout; self.startTimeout = startTimeout
        self.policy = policy
    }

    /// Safety net when the owner drops a running source without `stop()`: no waiting, teardown runs in the background.
    deinit {
        watchdog?.cancel()
        if let pipeline {
            pipeline.drain.cancel()
            let hardware = self.hardware, objects = pipeline.objects
            controlQueue.async { Self.tearDown(hardware, objects) }
        }
    }

    /// Test hooks: rebuilds finished so far in this recording (nil while one is under way), and how many times the
    /// watchdog has looked.
    var finishedRebuilds: Int? { rebuildTask == nil ? rebuilds : nil }
    var watchdogLooks: Int { looks }
    private var looks = 0
    /// Test hook: true once everything queued on the control queue so far has run.
    func controlQueueIsIdle() async -> Bool { await controlQueue.runAwaiting(timeout: .seconds(1)) {} }

    /// Auto-start is off, so `AudioDeviceStart` runs the tap at once and it delivers zeros until somebody plays.
    ///
    /// On, the start "should wait for the first tap that receives audio" (AudioHardware.h), and other processes' input
    /// starts were seen to wait with it. In the diagnostics of a 0.8.7 recording begun on a quiet Mac the tap never
    /// started, and Zoom, opening the microphone after it, timed out in `AudioDeviceStart` every 14 s
    /// (`StartIOThread … Error: 0x3C`) and did not get into the meeting. Other recorders report the same and that
    /// off cures it; Chromium's tap has it off too.
    public static func aggregateDescription(tapUUID: String, layout: AggregateLayout, outputUID: String?) -> [String: any Sendable] {
        var d: [String: any Sendable] = [
            kAudioAggregateDeviceNameKey: "AutoNote System Audio",
            kAudioAggregateDeviceUIDKey: aggregateUIDPrefix + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUUID, kAudioSubTapDriftCompensationKey: true] as [String: any Sendable]],
        ]
        if layout == .withOutputClock, let outputUID {
            d[kAudioAggregateDeviceMainSubDeviceKey] = outputUID
            d[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: outputUID] as [String: any Sendable]]
        }
        return d
    }

    public func statistics() -> SourceStatistics {
        SourceStatistics(callbacks: counters.callbacks.load(ordering: .relaxed),
                         frames: counters.frames.load(ordering: .relaxed),
                         droppedFrames: retiredDropped + (pipeline?.ring.droppedFrames ?? 0))
    }

    public func start(onBuffer: @Sendable @escaping (AudioChunk) -> Void) async throws {
        guard case .idle = state else { throw AudioSourceError.alreadyStarted }
        state = .starting
        stopRequestedWhileStarting = false
        counters = IOCounters()
        retiredDropped = 0

        if let refused = await permissionRefusal() {
            Self.logger.error("system audio is not recorded: permission \(refused.rawValue, privacy: .public), no tap created")
            state = .idle
            throw AudioSourceError.systemAudioPermission(refused)
        }

        // Bounded wait. What a bring-up has made by the timeout is destroyed at once, what it makes later as it
        // arrives; its objects are never used.
        guard let result = await bringUp(timeout: startTimeout) else {
            Self.logger.error("start timeout")
            state = .idle
            throw AudioSourceError.timedOut(call: "AudioDeviceStart")
        }
        let up: BringUp
        do {
            up = try result.get()
        } catch {
            state = .idle
            throw error
        }
        guard let made = makePipeline(up, onBuffer: onBuffer) else {
            state = .idle
            await teardown(up.objects)
            throw AudioSourceError.unsupportedFormat
        }
        pipeline = made
        self.onBuffer = onBuffer
        resetRecoveryState()
        state = .running
        watchdog = makeWatchdog()
        if stopRequestedWhileStarting { await stop() }
    }

    /// nil when the tap may be created; otherwise why not. While undetermined it asks (the system dialog) and waits
    /// for the answer at most `startTimeout`: the dialog stays up after that, and its answer counts from the next
    /// recording on.
    /// `.notDetermined` is returned only when that wait ran out, so "asked and not answered" is what it means.
    private func permissionRefusal() async -> SystemAudioPermissionStatus? {
        let permission = self.permission
        let status = permission.status()
        Self.logger.notice("system audio permission: \(status.rawValue, privacy: .public)")
        switch status {
        case .authorized, .unknown: return nil
        case .denied: return .denied
        case .notDetermined:
            Self.logger.notice("system audio permission is undetermined: asking")
            // nil: the time ran out with the dialog still up.
            let (answers, answer) = AsyncStream<Bool?>.makeStream()
            let asking = Task { answer.yield(await permission.request()); answer.finish() }
            let timeout = Task { [startTimeout] in
                try? await Task.sleep(for: startTimeout)
                answer.yield(nil); answer.finish()
            }
            defer { asking.cancel(); timeout.cancel() }
            var answered: Bool?
            for await value in answers { answered = value; break }
            switch (answered, permission.status()) {
            case (true?, _), (_, .authorized): return nil
            case (_, .denied): return .denied
            case (nil, _): return .notDetermined
            case (false?, _):
                // Refused without a denial on record: no dialog can have been answered (the system may not put one
                // up at all, as on a managed Mac). The check has told nothing, so the tap is tried as before it existed.
                Self.logger.error("system audio permission: the request came back refused but nothing is on record; going ahead without the check")
                return nil
            }
        }
    }

    /// The watchdog and any rebuild end first; then the teardown (bounded wait), then the drain task empties the ring
    /// and flushes.
    public func stop() async {
        switch state {
        case .idle: return
        case .starting: stopRequestedWhileStarting = true; return
        case .running:
            state = .idle
            watchdog?.cancel(); watchdog = nil
            // A rebuild sees `.idle` after its next await and stops; a tap it had already brought up lands in
            // `pipeline`, so the lines below tear it down.
            if let rebuildTask { await rebuildTask.value }
            rebuildTask = nil
            if let old = pipeline {
                pipeline = nil
                await retire(old)
            }
            onBuffer = nil
            if rebuilds > 0 {
                Self.logger.notice("system tap stopped after \(self.rebuilds, privacy: .public) rebuild(s)\(self.gaveUp ? " (gave up)" : "", privacy: .public)")
            }
        }
    }

    // MARK: - Recovery

    private func resetRecoveryState() {
        let now = clock.now().seconds
        lastRecords = 0
        lastCallbackAt = now
        lastNonZeroCallbacks = counts.nonZeroCallbacks
        lastNonZeroAt = now
        othersPlayingSince = nil
        pipelineSince = now
        rebuilds = 0
        consecutiveFailures = 0
        rebuildsInBudget = 0
        healthySince = nil
        nextStallRebuildAt = now
        formatWait = policy.formatRebuildInterval
        formatRetryWait = policy.retryDelay
        nextFormatRebuildAt = now
        zeroWait = policy.zeroTimeout
        nextZeroRebuildAt = now
        zeroRebuildsInStretch = 0
        zeroRebuildsUsed = 0
        lastRoute = nil
        routeChangedAt = nil
        calledBack = false
        inputWaitingSince = nil
        inputWatchSaid = false
        saidNotCallingBack = false
        inputWatchWarnings = 0
        downAfter = nil
        gaveUp = false
    }

    private func makeWatchdog() -> Task<Void, Never> {
        let interval = policy.checkInterval
        return Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self else { return }
                await self.check()
            }
        }
    }

    /// One look at the tap. Decides whether a rebuild is due; never runs two rebuilds at once. After a give-up it
    /// only keeps recording whether another process plays, so the manifest still counts the seconds that went missing.
    private func check() async {
        guard case .running = state, rebuildTask == nil else { return }
        let hardware = self.hardware, exclude = excludeBundleIDs, knownRoute = lastRoute, aggregate = layout == .tapOnly ? pipeline?.objects.aggregate : nil   // as in `bringUp`
        let asksAboutInput = pipeline != nil && clock.now().seconds - max(lastCallbackAt, pipelineSince) >= policy.inputWatchAfter
        // Every hardware call stays off the actor, the route's description (read only when the route changed) too.
        async let extra: (format: AudioStreamBasicDescription?, input: Bool?)? = extraProbeQueue.runAwaiting(timeout: policy.probeTimeout, {
            (aggregate.flatMap { hardware.inputStreamFormat($0) },
             asksAboutInput ? hardware.otherProcessIsRunningInput(excludingBundleIDs: exclude) : nil)
        }, abandoned: { _ in })
        let answer: (playing: Bool?, route: String?, description: String?)? = await probeQueue.runAwaiting(timeout: policy.probeTimeout, {
            let route = hardware.outputRouteToken()
            let changed = if let route, let knownRoute { route != knownRoute } else { false }
            return (hardware.otherProcessIsPlayingAudio(excludingBundleIDs: exclude), route, changed ? hardware.routeDescription() : nil)
        }, abandoned: { _ in })
        let more = await extra
        // `stop()` may have run while this look waited on the probe queue.
        guard case .running = state, rebuildTask == nil else { return }
        defer { looks += 1 }
        let now = clock.now().seconds
        // Unknown (no answer in time, or the system does not tell) counts as "nobody plays": never a reason to rebuild.
        let playing = answer?.playing == true
        counts.recordOutputPoll(at: now, othersPlaying: playing)
        watchOthersInput(running: more?.input == true, now: now)
        if gaveUp {
            // The last tap stayed up. Sound on it means the track is being recorded after all: the failure is taken
            // back and the watch goes on with a fresh budget.
            guard pipeline != nil, counts.nonZeroCallbacks != lastNonZeroCallbacks else { return }
            gaveUp = false
            consecutiveFailures = 0; rebuildsInBudget = 0; healthySince = now
            lastCallbackAt = now; nextStallRebuildAt = now
            Self.logger.notice("system audio is heard again on the tap that was given up on: recording it")
            counts.reportRecovered()
        }
        if let at = routeChangedAt, now - at > policy.routeChangeWindow { routeChangedAt = nil }
        if let route = answer?.route {
            if let last = lastRoute, last != route {
                // The usual moment for a tap to go deaf: zeros get a shorter wait once, and the back-off starts over.
                // Zeros that were already going on wait the shorter time too, so the new output can settle.
                Self.logger.notice("system tap: default output device changed \(answer?.description ?? "", privacy: .public)")
                routeChangedAt = now
                zeroRebuildsUsed = 0
                zeroWait = policy.zeroTimeout
                nextZeroRebuildAt = now + policy.zeroTimeoutAfterRouteChange
            }
            lastRoute = route
        }

        let records = pipeline?.ring.recordsWritten ?? 0
        if records != lastRecords {
            lastRecords = records
            lastCallbackAt = now
            if !calledBack {
                calledBack = true
                Self.logger.notice("\(SystemTapLog.firstCallback, privacy: .public) within \(Self.seconds(now - self.pipelineSince), privacy: .public) s of its start")
            } else if saidNotCallingBack {
                Self.logger.notice("\(SystemTapLog.callingBackAgain, privacy: .public)")
            }
            saidNotCallingBack = false
            if consecutiveFailures > 0 {
                Self.logger.notice("system tap callbacks are back after rebuild")
            }
            consecutiveFailures = 0
            let since = healthySince ?? now
            healthySince = since
            if rebuildsInBudget > 0, now - since >= policy.rebuildBudgetReset {
                Self.logger.notice("system tap ran \(Self.seconds(now - since), privacy: .public) s without a rebuild: rebuild budget reset (\(self.rebuildsInBudget, privacy: .public) used)")
                rebuildsInBudget = 0
            }
        }
        let nonZero = counts.nonZeroCallbacks
        if nonZero != lastNonZeroCallbacks {
            lastNonZeroCallbacks = nonZero
            lastNonZeroAt = now
            if zeroRebuildsInStretch > 0 {
                Self.logger.notice("system audio is non-zero again after \(self.zeroRebuildsInStretch, privacy: .public) rebuild(s) for zeros")
            }
            zeroRebuildsInStretch = 0
            zeroRebuildsUsed = 0
            zeroWait = policy.zeroTimeout
            nextZeroRebuildAt = now
            // `routeChangedAt` stays: the sample may be from just before the change (the look that sees the change
            // usually sees it too). It ends with the first rebuild or after `routeChangeWindow`.
            counts.reportArrivingAgain()
        }

        // A tap that could not be brought up again is down, whoever plays.
        if pipeline == nil {
            if let cause = downAfter {
                // It was delivering until a rebuild for zeros or for a new format took it down: bring it up again at the
                // next wait of that kind, outside the budget and without ever giving up. (The zeros may have been plain
                // silence; with a new format it was real sound, and the waits are short.)
                // Meanwhile nothing of the track is recorded, which is told like zeros that do not end.
                if playing { othersPlayingSince = othersPlayingSince ?? now }
                let silent = now - max(lastNonZeroAt, othersPlayingSince ?? now)
                if playing, !counts.isPaused, silent >= policy.notArrivingAfter { counts.reportNotArriving(seconds: Int(silent)) }
                guard now >= (cause == .format ? nextFormatRebuildAt : nextZeroRebuildAt) else { return }
                rebuildTask = Task { await self.rebuild(reason: "tap is down after a rebuild", cause) }
                return
            }
            await rebuildForStall(reason: "tap is not running", now: now)
            return
        }
        // Samples in another format than the pipeline's would be recorded at the wrong speed. Not a fault of the tap.
        if let format = pipeline?.format, let delivered = more?.format, Self.isUsable(delivered) {
            if !Self.sameFormat(delivered, format) {
                if now >= nextFormatRebuildAt {
                    let reason = "the tap's format changed from \(Self.describe(format)) to \(Self.describe(delivered))"
                    rebuildTask = Task { await self.rebuild(reason: reason, .format, delivers: delivered) }
                    return
                }
            } else if now - pipelineSince >= policy.rebuildBudgetReset { formatWait = policy.formatRebuildInterval }
        }
        // A paused recording writes nothing, so nothing can be missing: like nobody playing, and the waits start
        // over at the resume.
        guard playing, !counts.isPaused else {
            othersPlayingSince = nil
            return
        }
        let playingSince = othersPlayingSince ?? now
        othersPlayingSince = playingSince

        // Nothing is expected before somebody plays, nor before this tap came up.
        let quiet = now - max(lastCallbackAt, playingSince, pipelineSince)
        if quiet >= policy.stallTimeout {
            await rebuildForStall(reason: "no callbacks for \(Self.seconds(quiet)) s while another process plays audio", now: now)
            return
        }
        // Zeros are judged only on a tap that calls back; one that does not is the stall's business above.
        let zeros = now - max(lastNonZeroAt, playingSince)
        let early = routeChangedAt.map { min(zeros, now - $0) >= policy.zeroTimeoutAfterRouteChange } ?? false
        guard lastRecords > 0, zeros >= policy.zeroTimeout || early else { return }
        if zeroRebuildsInStretch > 0, zeros >= policy.notArrivingAfter {
            counts.reportNotArriving(seconds: Int(zeros))   // once per stretch of zeros
        }
        // Zeros that outlasted their rebuilds are silence as far as anyone can tell: the tap is left alone.
        guard zeroRebuildsUsed < policy.maxZeroRebuilds, now >= nextZeroRebuildAt else { return }
        routeChangedAt = nil
        let reason = "only zero samples for \(Self.seconds(zeros)) s while another process plays audio\(early ? ", after the output device changed" : "")"
        rebuildTask = Task { await self.rebuild(reason: reason, .zeros) }
    }

    /// Diagnostics only. From outside nobody can see that another app's microphone start hangs; what can be seen is the
    /// shape it had: that app counts as running input while this tap has not called back.
    private func watchOthersInput(running: Bool, now: Double) {
        guard running else { inputWaitingSince = nil; inputWatchSaid = false; return }
        let since = inputWaitingSince ?? now
        inputWaitingSince = since
        guard !inputWatchSaid, now - since >= policy.inputWatchAfter else { return }
        inputWatchSaid = true
        saidNotCallingBack = true
        inputWatchWarnings += 1
        Self.logger.error("\(SystemTapLog.othersWaiting, privacy: .public) for \(Self.seconds(now - since), privacy: .public) s while \(SystemTapLog.notCalledBackFor, privacy: .public)\(Self.seconds(now - max(self.lastCallbackAt, self.pipelineSince)), privacy: .public) s (\(self.calledBack ? "it had started" : "it never started", privacy: .public)): that microphone's start may be waiting behind the tap")
    }

    private func rebuildForStall(reason: String, now: Double) async {
        guard now >= nextStallRebuildAt else { return }
        if consecutiveFailures >= policy.maxConsecutiveFailures || rebuildsInBudget >= policy.maxRebuilds {
            await giveUp(reason: reason)
            return
        }
        rebuildTask = Task { await self.rebuild(reason: reason, .stall) }
    }

    /// Why a tap is rebuilt: what the rebuild is counted against. Only `.stall` can end in giving up.
    private enum RebuildCause { case stall, zeros, format }

    /// Tear down → bring up → new ring, converter and drain. `delivers`: the format the running tap was seen to have;
    /// the new one is read in it, whatever its aggregate says before it runs (or the two could differ for ever).
    private func rebuild(reason: String, _ cause: RebuildCause, delivers: AudioStreamBasicDescription? = nil) async {
        defer { rebuildTask = nil }
        let stall = cause == .stall
        rebuilds += 1
        let attempt = rebuilds
        var backoff = 0.0
        if stall {
            rebuildsInBudget += 1
            consecutiveFailures += 1
            healthySince = nil
            // Exponential back-off for the next attempt if this one brings no callback.
            backoff = policy.retryDelay * Double(1 << min(consecutiveFailures - 1, 6))
        } else if cause == .zeros {
            zeroRebuildsInStretch += 1
            zeroRebuildsUsed += 1
        }
        counts.noteRestart()
        let hardware = self.hardware
        let route = await probeQueue.runAwaiting(timeout: policy.probeTimeout, { hardware.routeDescription() }, abandoned: { _ in }) ?? ""
        Self.logger.notice("system tap rebuild #\(attempt, privacy: .public) (\(reason, privacy: .public)) \(route, privacy: .public)")

        if let old = pipeline {
            pipeline = nil
            await retire(old)       // the old ring's tail is emitted at its own timeline position
        }
        guard case .running = state, let onBuffer else { return }

        // A bring-up that outlives the wait is let go of by itself.
        let result = await bringUp(timeout: stopTimeout, delivers: delivers)
        // If `stop()` arrived meanwhile, it waits for this task and then retires `pipeline`; so a tap that came up
        // still gets its pipeline here, or nobody would tear it down.
        let stopping: Bool = if case .running = state { false } else { true }
        let after = clock.now().seconds
        guard let result else {
            if !stopping { fail(attempt, AudioSourceError.timedOut(call: "AudioDeviceStart"), cause, backoff: backoff, now: after) }
            return
        }
        switch result {
        case .failure(let error):
            if !stopping { fail(attempt, error, cause, backoff: backoff, now: after) }
        case .success(let up):
            guard let made = makePipeline(up, onBuffer: onBuffer) else {
                await teardown(up.objects)
                if !stopping { fail(attempt, AudioSourceError.unsupportedFormat, cause, backoff: backoff, now: after) }
                return
            }
            pipeline = made
            downAfter = nil
            lastRecords = 0
            calledBack = false
            lastCallbackAt = after
            pipelineSince = after
            switch cause {
            case .stall:
                nextStallRebuildAt = after + backoff
            case .zeros:
                zeroWait = min(zeroWait * 2, policy.zeroRetryMax)
                nextZeroRebuildAt = after + zeroWait
            case .format:
                nextFormatRebuildAt = after + formatWait
                formatWait = min(formatWait * 2, policy.formatRebuildMax)
                formatRetryWait = policy.retryDelay
            }
            Self.logger.notice("system tap rebuild #\(attempt, privacy: .public) restarted the tap (\(Self.describe(up.format), privacy: .public))")
            if cause == .zeros, zeroRebuildsUsed == policy.maxZeroRebuilds {
                Self.logger.notice("system tap: \(self.zeroRebuildsUsed, privacy: .public) rebuild(s) for zeros used; if the zeros go on they are taken as silence, no more rebuilds until a non-zero sample arrives or the output device changes")
            }
        }
    }

    /// After a rebuild for zeros or a new format, the tap was calling back: the failure never counts towards giving up
    /// (see `check()`). It is brought up again after the next zero wait; for a new format soon, as sound was arriving.
    private func fail(_ attempt: Int, _ error: any Error, _ cause: RebuildCause, backoff: Double, now: Double) {
        switch cause {
        case .stall:
            nextStallRebuildAt = now + max(backoff, policy.retryDelay)
        case .zeros:
            downAfter = cause
            zeroWait = min(zeroWait * 2, policy.zeroRetryMax)
            nextZeroRebuildAt = now + zeroWait
        case .format:
            downAfter = cause
            nextFormatRebuildAt = now + formatRetryWait
            formatRetryWait = min(formatRetryWait * 2, policy.formatRebuildMax)
        }
        Self.logger.error("system tap rebuild #\(attempt, privacy: .public) failed: \(String(describing: error), privacy: .public)")
    }

    /// Stops rebuilding and tells the owner. The last tap stays up until `stop()`: should the system start calling it
    /// again, that audio is still recorded, and non-zero samples on it take the failure back (`check()`).
    private func giveUp(reason: String) async {
        guard case .running = state, !gaveUp else { return }
        gaveUp = true
        let message = "system audio stopped arriving and \(rebuilds) rebuild(s) did not bring it back (\(reason))"
        Self.logger.error("\(SystemTapLog.gaveUp, privacy: .public) after \(self.rebuilds, privacy: .public) rebuild(s): \(reason, privacy: .public)")
        counts.reportFailure(message)
    }

    /// Teardown (bounded wait), then the drain empties the ring and flushes; the ring's dropped frames are kept.
    private func retire(_ old: Pipeline) async {
        await teardown(old.objects)
        old.drain.cancel()
        await old.drain.value
        let dropped = old.ring.droppedFrames
        retiredDropped += dropped
        counts.addDroppedFrames(dropped)
    }

    private func makePipeline(_ up: BringUp, onBuffer: @Sendable @escaping (AudioChunk) -> Void) -> Pipeline? {
        guard let converter = try? SampleConverter(inputSampleRate: up.format.mSampleRate,
                                                   inputChannels: Int(up.format.mChannelsPerFrame)) else { return nil }
        let drain = SourceDrain.makeTask(track: track, ring: up.ring, converter: converter, inputRate: up.format.mSampleRate,
                                         clock: clock, health: counts, onBuffer: onBuffer)
        return Pipeline(objects: up.objects, ring: up.ring, drain: drain, format: up.format)
    }

    /// Runs the bring-up on `controlQueue`, waiting at most `timeout`; nil when the wait timed out. What exists by then
    /// is let go of right away (`release`), and what the late bring-up still makes is torn down on the queue.
    private func bringUp(timeout: Duration, delivers: AudioStreamBasicDescription? = nil) async -> Result<BringUp, any Error>? {
        let hardware = self.hardware, layout = self.layout, ioQueue = self.ioQueue, counters = self.counters
        let spec = TapSpec(excludeBundleIDs: excludeBundleIDs)
        let objects = Objects()
        let result = await controlQueue.runAwaiting(timeout: timeout, {
            Result { try Self.bringUp(hardware, spec: spec, layout: layout, objects: objects, delivers: delivers, ioQueue: ioQueue, counters: counters) }
        }, abandoned: { late in
            if case .success(let up) = late { Self.tearDown(hardware, up.objects) }
        })
        if result == nil { release(objects, after: SystemTapLog.startHung) }
        return result
    }

    /// Destroys the aggregate and the tap without waiting for the control queue, where a call hangs. The tap waits a
    /// second for its aggregate to go first, and goes anyway.
    private func release(_ objects: Objects, after reason: String) {
        objects.giveUp()
        let hardware = self.hardware
        Self.logger.error("\(reason, privacy: .public): letting go of the tap from the side")
        let aggregateGone = DispatchSemaphore(value: 0)
        aggregateReleaseQueue.async {
            _ = objects.destroyAggregate(hardware)
            aggregateGone.signal()
        }
        tapReleaseQueue.async {
            let inTime = aggregateGone.wait(timeout: .now() + 1) == .success
            if objects.destroyTap(hardware) {
                Self.logger.notice("\(SystemTapLog.destroyedFromTheSide, privacy: .public)\(inTime ? ", after its aggregate" : "; its aggregate has not gone yet", privacy: .public)")
            }
        }
    }

    private static func seconds(_ s: Double) -> String { String(format: "%.1f", s) }

    /// Interleaved or planar Float32 linear PCM: what the IOProc and the converter take.
    private static func isUsable(_ f: AudioStreamBasicDescription) -> Bool {
        f.mFormatID == kAudioFormatLinearPCM && f.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && f.mBitsPerChannel == 32 && f.mChannelsPerFrame > 0 && f.mSampleRate > 0
    }

    private static func sameFormat(_ a: AudioStreamBasicDescription, _ b: AudioStreamBasicDescription) -> Bool {
        a.mSampleRate == b.mSampleRate && a.mChannelsPerFrame == b.mChannelsPerFrame
    }

    private static func describe(_ f: AudioStreamBasicDescription) -> String {
        "\(Int(f.mSampleRate.rounded())) Hz \(Int(f.mChannelsPerFrame)) ch"
    }

    // MARK: - Hardware sequences (run on `controlQueue`)

    /// createTap → tapFormat → (defaultOutputDeviceUID) → createAggregate → (inputStreamFormat) → createIOProc → start.
    /// On failure, or when the waiting side gave up meanwhile, destroys what was created (reverse order) and rethrows.
    private nonisolated static func bringUp(_ hw: any TapHardware, spec: TapSpec, layout: AggregateLayout, objects: Objects,
                                            delivers: AudioStreamBasicDescription?, ioQueue: DispatchQueue, counters: IOCounters) throws -> BringUp {
        try objects.checkStillWanted()      // it may have waited in line behind a call that hung
        let tap = try hw.createTap(spec)
        objects.add(tap: tap.id)
        do {
            try objects.checkStillWanted()
            var format = try hw.tapFormat(tap.id)
            guard isUsable(format) else { throw AudioSourceError.unsupportedFormat }
            let outputUID = layout == .withOutputClock ? try hw.defaultOutputDeviceUID() : nil
            let agg = try hw.createAggregate(aggregateDescription(tapUUID: tap.uuid, layout: layout, outputUID: outputUID))
            objects.add(aggregate: agg)
            try objects.checkStillWanted()
            // `tapOnly`: the tap is the aggregate's one input stream. With an output device inside the stream may be its.
            if layout == .tapOnly, let delivered = delivers ?? hw.inputStreamFormat(agg), isUsable(delivered) {
                if !sameFormat(delivered, format) {
                    logger.notice("the tap says \(describe(format), privacy: .public), its aggregate delivers \(describe(delivered), privacy: .public): reading the latter")
                }
                format = delivered
            }
            let channels = Int(format.mChannelsPerFrame)
            let ring = AudioRingBuffer(channels: channels, capacityFrames: Int(format.mSampleRate * 10), recordCapacity: 4096)
            let p = try hw.createIOProc(agg, queue: ioQueue, block: makeIOBlock(ring: ring, counters: counters, channels: channels))
            objects.add(proc: p)
            try objects.checkStillWanted()
            try hw.start(agg, p)
            logger.notice("\(SystemTapLog.created, privacy: .public) (\(describe(format), privacy: .public), layout: \(layout == .tapOnly ? "tapOnly" : "withOutputClock", privacy: .public), \(SystemTapLog.autoStartOff, privacy: .public)) \(hw.routeDescription(), privacy: .public)")
            return BringUp(objects: objects, ring: ring, format: format)
        } catch {
            objects.stopIO(hw, started: false)
            objects.destroyDevices(hw)
            throw error
        }
    }

    /// stop → destroyIOProc → destroyAggregate → destroyTap; every step runs even if an earlier one fails.
    private nonisolated static func tearDown(_ hw: any TapHardware, _ o: Objects) {
        o.stopIO(hw, started: true)
        guard o.destroyDevices(hw) else { return }
        logger.notice("\(SystemTapLog.destroyed, privacy: .public) \(hw.routeDescription(), privacy: .public)")
    }

    private nonisolated static func logFailure(_ body: () throws -> Void) {
        do { try body() } catch { logger.error("teardown step failed: \(String(describing: error), privacy: .public)") }
    }

    /// Runs the teardown on `controlQueue`; gives up waiting after `stopTimeout` and then destroys the tap from the side.
    private func teardown(_ objects: Objects) async {
        let hardware = self.hardware
        let finished = await controlQueue.runAwaiting(timeout: stopTimeout) { Self.tearDown(hardware, objects) }
        if !finished { release(objects, after: "teardown timeout") }
    }

    // MARK: - Real-time and drain

    /// The IOProc body: count, then copy into the ring. No locks, allocation, logging or I/O.
    private nonisolated static func makeIOBlock(ring: AudioRingBuffer, counters: IOCounters, channels: Int) -> AudioDeviceIOBlock {
        let bytesPerFrame = channels * MemoryLayout<Float>.size
        return { _, inInputData, inInputTime, _, _ in
            let abl = inInputData
            counters.callbacks.add(1, ordering: .relaxed)   // every invocation, even an empty one
            guard abl.pointee.mNumberBuffers > 0 else { return }
            let first = abl.pointee.mBuffers
            // Interleaved: one buffer holds all channels; planar: each buffer holds one channel.
            let frameBytes = Int(first.mNumberChannels) == channels ? bytesPerFrame : MemoryLayout<Float>.size
            let frames = Int(first.mDataByteSize) / frameBytes
            guard frames > 0 else { return }
            counters.frames.add(frames, ordering: .relaxed)
            ring.write(abl, frameCount: frames, hostTime: inInputTime.pointee.mHostTime, sampleTime: inInputTime.pointee.mSampleTime)
        }
    }
}
