import Foundation
import os

/// One live recording at a time: two sources → per-track segmented WAV writers, with the manifest kept current.
///
/// Public operations run one at a time (`OperationGate`), so a long `start` or `stop` never interleaves with a
/// `pause` or `bookmark`. Audio does not go through the gate: the sources yield into a `ChunkQueue` and one consumer
/// task handles chunks in arrival order (silence monitor → writer → `audio(for:)` subscriber).
public actor RecordingSession {
    public struct Configuration: Sendable, Equatable {
        public var language: Language
        public var microphoneUID: String?     // nil = 既定入力（手動開始、要件書 §5.1）
        public var device: DeviceRef?         // 起点機材。nil なら sources.inputDevice(uid: microphoneUID)

        public init(language: Language, microphoneUID: String? = nil, device: DeviceRef? = nil) {
            self.language = language; self.microphoneUID = microphoneUID; self.device = device
        }
    }

    public static let minimumDurationSeconds: Double = 60
    /// Below this much free space on the recordings volume, `.diskSpaceLow` is sent (once per meeting).
    public static let diskWarningBytes: Int64 = 1_000_000_000
    /// Below this, a meeting does not start and a running one stops with `.diskFull` (the audio so far is kept).
    public static let diskStopBytes: Int64 = 500_000_000
    /// Disk checks happen at most this often on the meeting timeline.
    public static let diskCheckEverySeconds: Double = 10

    private static let logger = AudioLog(category: "RecordingSession")

    let paths: AppPaths
    let manifests: ManifestStore
    nonisolated let sources: any AudioSourceFactory
    let host: any HostClock
    let disk: any DiskSpaceProvider
    let now: @Sendable () -> Date
    let tickInterval: Duration
    let timeZone: TimeZone

    public private(set) var state: SessionState = .idle
    /// The person muted the microphone for this meeting (`setMicrophoneMuted`): its chunks are dropped where paused
    /// audio is dropped, the source itself keeps running, and system audio is recorded as usual. False when idle.
    public var microphoneMuted: Bool { micMutes.last.map { $0.end == nil } ?? false }
    /// The muted stretches of this meeting, in order; only the last can be open. The same list goes to the manifest
    /// (`mic_mutes`). A microphone chunk is dropped by where it starts on the timeline, not by when it is handled, so
    /// what was captured after the mute is never written, nor what was captured before the unmute.
    var micMutes: [PauseInterval] = []
    private let broadcaster = EventBroadcaster<RecordingEvent>()
    var audioSubscribers: [Track: (id: UUID, continuation: AsyncStream<AudioChunk>.Continuation)] = [:]

    // Per meeting; set by `start`, cleared by `stop` or a failed start.
    private var meetingID: MeetingID?
    private var clock: MeetingClock?
    private var startedAt = Date(timeIntervalSince1970: 0)
    var writers = TrackWriters()
    var monitor: SilenceMonitor?
    /// One's own voice missing for minutes, at any point of the recording (`audioNotArriving(.mic, …)`).
    var micSilence = MicSilenceWatch()
    private var silenceWarning = false
    /// Of `failedTracks`, those whose writer failed: they stay failed whatever the source does later.
    private var writerFailedTracks: Set<Track> = []
    /// Tracks `audioNotArriving` was sent for and `audioArrivingAgain` not yet.
    private var toldNotArriving: Set<Track> = []
    /// Since when the microphone is detached (`detachMicrophone`) without having come back.
    private var micDetachedAt: TimelineTime?
    /// The microphone was detached and nothing has tried to attach one since: the user was told that the device is
    /// gone. After a try its silence counts again, also when the try failed and the recording goes on without one.
    private var micAwaited = false
    /// Tracks whose source or writer failed during this meeting (`.sourceFailed`): lossy whatever their counters say.
    private var failedTracks: Set<Track> = []
    private var lastDiskCheck: TimelineTime?
    private var diskLowReported = false
    private var diskStopRequested = false
    var stats: [Track: TrackStatistics] = [:]
    var recentPeaks: [Track: RecentPeakWindow] = [:]
    private var micSource: (any AudioSource)?
    private var systemSource: (any AudioSource)?
    private var ticker: Task<Void, Never>?
    /// Every source each track had in this meeting (a re-attached microphone adds one), for `manifest.audioHealth`.
    private var healthSources: [Track: [SourceHealth]] = [:]
    private var routeMonitor: (any AudioRouteMonitoring)?

    // Chunk pipeline (RecordingSession+Pipeline.swift; internal rather than private for that file).
    var queue: ChunkQueue?
    var consumer: Task<Void, Never>?
    var processed = 0
    var idleWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    private var saver: ManifestSaver?
    private var gate = OperationGate()

    public init(paths: AppPaths, manifests: ManifestStore, sources: any AudioSourceFactory,
                host: any HostClock = MachHostClock(), disk: any DiskSpaceProvider = SystemDiskSpace(),
                now: @escaping @Sendable () -> Date = { Date() }, tickInterval: Duration = .seconds(1),
                timeZone: TimeZone = .current) {
        self.paths = paths; self.manifests = manifests; self.sources = sources; self.host = host; self.disk = disk
        self.now = now; self.tickInterval = tickInterval; self.timeZone = timeZone
    }

    /// アプリ用の組み立て（`AppEnvironment.make` が使う）。
    public static func live(paths: AppPaths, settings: Settings, clock: any HostClock = MachHostClock()) -> RecordingSession {
        RecordingSession(paths: paths, manifests: ManifestStore(paths: paths),
                         sources: LiveAudioSourceFactory(voiceProcessing: settings.voiceProcessing),
                         host: clock, disk: SystemDiskSpace())
    }

    // MARK: - Queries

    /// A new subscription each call; every subscriber gets the same events from now on. Streams live as long as the
    /// app (they span meetings); only cancelling one removes it.
    public func events() -> AsyncStream<RecordingEvent> { broadcaster.subscribe() }

    var subscriberCount: Int { broadcaster.count }

    public func elapsed() -> TimelineTime {
        guard state != .idle, let clock else { return .zero }
        return clock.now()
    }

    /// Live chunks of `track` for real-time transcription. Not fed while paused (the microphone: nor while muted); finished at `stop` and when a `start`
    /// fails (so a stream made before a failed start never receives a later meeting's chunks).
    /// Calling again finishes the previous stream.
    public func audio(for track: Track) -> AsyncStream<AudioChunk> {
        audioSubscribers[track]?.continuation.finish()
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream()
        let id = UUID()
        continuation.onTermination = { [weak self] _ in Task { await self?.removeAudioSubscriber(track, id) } }
        audioSubscribers[track] = (id, continuation)
        return stream
    }

    private func removeAudioSubscriber(_ track: Track, _ id: UUID) {
        if audioSubscribers[track]?.id == id { audioSubscribers[track] = nil }
    }

    public func statistics() -> [Track: TrackStatistics] { stats }

    /// The peak of each track over the last second at `clock.now()`, `[mic, system]` in that order; `[]` when idle.
    /// Paused audio is dropped before it is observed, so the values fall to `-infinity` while paused; so does the
    /// microphone's while it is muted.
    public func levels() -> [TrackLevel] {
        guard state != .idle, let clock else { return [] }
        let now = clock.now()
        return [Track.mic, .system].map { TrackLevel(track: $0, peakDBFS: recentPeaks[$0, default: RecentPeakWindow()].peak(at: now)) }
    }

    // MARK: - Operations

    public func start(_ configuration: Configuration) async throws -> MeetingID {
        try await serialized { try await performStart(configuration) }
    }

    public func pause() async throws {
        try await serialized {
            let (id, clock) = try active()
            guard case .recording = state else { throw RecordingError.alreadyPaused }
            let at = clock.now()
            await waitUntilIdle()                       // chunks that arrived before the pause are still written
            state = .paused(id)
            updateSourcesPaused()
            let (changes, failures) = writers.transition { try $0.close(at: at) }
            await reportWriterFailures(failures)        // before the save, so a save failure cannot skip the report
            try await persist { $0.pauses.append(PauseInterval(start: at)); $0.apply(changes) }
            broadcaster.yield(.paused(at))
        }
    }

    /// May throw after the session is already back in `.recording`, continuing with the tracks that reopened
    /// (a track whose new segment could not be created is reported with `.sourceFailed` and stays silent).
    public func resume() async throws {
        try await serialized {
            let (id, clock) = try active()
            guard case .paused = state else { throw RecordingError.notPaused }
            let at = clock.now()
            let (changes, failures) = writers.transition(skippingFailed: true) { try $0.open(at: at) }
            state = .recording(id)
            updateSourcesPaused()
            // Reported before the save, so a save failure cannot skip it.
            await reportWriterFailures(failures)
            try await persist { m in
                if let i = m.pauses.lastIndex(where: { $0.end == nil }) { m.pauses[i].end = at }
                m.apply(changes)
            }
            broadcaster.yield(.resumed(at))
            // The recording goes on with the tracks that opened; the caller still learns that resume was incomplete.
            if let (_, error) = failures.first { throw error }
        }
    }

    /// Mutes or unmutes the microphone for the rest of this meeting, while recording or paused. Nothing is done to the
    /// audio system: the source keeps delivering and its chunks that start inside the stretch are dropped, so the
    /// microphone track is silent for it (the writer fills it at the next chunk or at the stop; a chunk that began
    /// just before the mute is written whole, one that began just before the unmute is dropped whole). Setting the value it already has does
    /// nothing. Throws only `.notRecording`: a failed save of the interval is logged, the mute itself has taken effect.
    public func setMicrophoneMuted(_ muted: Bool) async throws {
        try await serialized {
            let (_, clock) = try active()
            guard microphoneMuted != muted else { return }
            let at = clock.now()
            if muted {
                micMutes.append(PauseInterval(start: at))
            } else {
                micMutes[micMutes.count - 1].end = at
            }
            let mutes = micMutes
            forgetMicSilence()
            updateSourcesPaused()
            broadcaster.yield(muted ? .microphoneMuted(at) : .microphoneUnmuted(at))
            Self.logger.notice("\(self.meetingID?.rawValue ?? "-", privacy: .public): microphone \(muted ? "muted" : "unmuted", privacy: .public) at \(String(format: "%.1f", at.seconds), privacy: .public) s")
            do {
                try await persist { $0.micMutes = mutes }
            } catch {
                Self.log("microphone mute save", error)
            }
        }
    }

    @discardableResult
    public func bookmark(note: String? = nil) async throws -> Bookmark {
        try await serialized {
            _ = try active()
            let bookmark = Bookmark(at: elapsed(), note: note)
            try await persist { $0.bookmarks.append(bookmark) }
            broadcaster.yield(.bookmarked(bookmark))
            return bookmark
        }
    }

    public func setLanguage(_ language: Language) async throws {
        try await serialized {
            _ = try active()
            try await persist { $0.language = language }
        }
    }

    /// 起点機材の切断。マイクの writer は開いたままにし、続きは次のチャンクか停止時の `close(at:)` が無音で埋める。
    public func detachMicrophone() async throws {
        try await serialized {
            _ = try active()
            guard let mic = micSource else { return }
            let at = elapsed()
            micSource = nil
            micDetachedAt = at
            micAwaited = true
            forgetMicSilence()
            await mic.stop()
            broadcaster.yield(.microphoneDetached(at))
        }
    }

    /// 機材の復帰。失敗したら音源のエラーをそのまま throw する（呼び手は nil = 既定入力で呼び直す）。
    public func attachMicrophone(deviceUID: String?) async throws {
        try await serialized {
            let (_, clock) = try active()
            guard let queue else { throw RecordingError.notRecording }
            micAwaited = false
            if let old = micSource {
                micSource = nil
                await old.stop()
            }
            let mic = sources.makeMicrophoneSource(deviceUID: deviceUID, clock: clock)
            try await mic.start(onBuffer: queue.onBuffer(for: .mic))
            micSource = mic
            micDetachedAt = nil
            if let id = meetingID { watchHealth(of: mic, track: .mic, meeting: id) }
            sourceRecovered(.mic)   // a microphone that failed to open or was given up on is recording again
            broadcaster.yield(.microphoneAttached(elapsed(), device: sources.inputDevice(uid: deviceUID)))
        }
    }

    public func stop(reason: StopReason = .manual) async throws -> Manifest {
        try await serialized { try await performStop(reason: reason) }
    }

    // MARK: - Test hooks

    /// Periodic work while recording: silence warnings and, every `diskCheckEverySeconds` of meeting time, free space.
    ///
    /// Rule: `tick()` never calls `stop` inline (it runs inside the ticker task, which `stop` cancels). When a tick must
    /// end the recording it spawns a `Task` that stops this meeting (`stop(meeting:reason:)`) and returns.
    /// Everything up to the first `await` runs in one actor turn, so a `stop` that has already begun (it clears
    /// `monitor`) is never followed by a tick's events or saves.
    func tick() async {
        guard state != .idle, var monitor else { return }
        let now = elapsed()
        let paused = if case .paused = state { true } else { false }
        let warnings = monitor.tick(now: now, paused: paused, micMuted: microphoneMuted)
        self.monitor = monitor
        for warning in warnings { broadcaster.yield(.silenceWarning(warning)) }
        let micExpected = !microphoneMuted && !micAwaited && !failedTracks.contains(.mic)
        if let seconds = micSilence.tick(now: now, paused: paused, expected: micExpected) { tellMicSilence(seconds) }
        checkDiskSpace(at: now)
        if !warnings.isEmpty, !silenceWarning {
            silenceWarning = true
            do { try await persist { $0.silenceWarning = true } } catch { Self.log("silence flag save", error) }
        }
    }

    /// Not a loss and no mark on the meeting: a headset's mute button looks the same. After the stop the meeting's
    /// row says so from the same count (`TrackHealth.longestSilenceSeconds`, `AudioLossPresentation.micSilentLabel`).
    private func tellMicSilence(_ seconds: Int) {
        Self.logger.notice("\(self.meetingID?.rawValue ?? "-", privacy: .public): the microphone has been silent for \(seconds, privacy: .public) s (\(self.micSilence.heard ? "heard before" : "never heard", privacy: .public)): telling")
        toldNotArriving.insert(.mic)
        broadcaster.yield(.audioNotArriving(.mic, seconds: seconds, heardBefore: micSilence.heard))
    }

    /// A chunk with sound ended a silence that was told.
    func micSilenceEnded() {
        guard toldNotArriving.remove(.mic) != nil else { return }
        Self.logger.notice("\(self.meetingID?.rawValue ?? "-", privacy: .public): the microphone is heard again")
        broadcaster.yield(.audioArrivingAgain(.mic))
    }

    /// The microphone was muted, unmuted or detached: what was told about its silence no longer holds (`NoticeRelay`
    /// takes the notice back on those events), and a later silence counts from zero.
    private func forgetMicSilence() {
        micSilence.startOver()
        toldNotArriving.remove(.mic)
    }

    private func checkDiskSpace(at now: TimelineTime) {
        guard !diskStopRequested else { return }
        if let last = lastDiskCheck, now.seconds - last.seconds < Self.diskCheckEverySeconds { return }
        lastDiskCheck = now
        let available: Int64
        do { available = try disk.availableBytes(for: paths.recordingsDirectory) } catch {
            Self.log("disk space check", error)
            return
        }
        if available < Self.diskWarningBytes, !diskLowReported {
            diskLowReported = true
            broadcaster.yield(.diskSpaceLow(availableBytes: available))
        }
        if available < Self.diskStopBytes, let id = meetingID {
            diskStopRequested = true
            Self.logger.notice("\(id.rawValue, privacy: .public): free space \(available, privacy: .public) bytes is below \(Self.diskStopBytes, privacy: .public), stopping (diskFull)")
            Task { await self.stop(meeting: id, reason: .diskFull) }
        }
    }

    /// `stop` for a stop requested by `tick()`: it waits its turn at the gate, so it must not end a later meeting.
    private func stop(meeting id: MeetingID, reason: StopReason) async {
        do {
            _ = try await serialized { () -> Manifest? in
                guard meetingID == id else { return nil }
                return try await performStop(reason: reason)
            }
        } catch {
            Self.log("\(reason.rawValue) stop", error)
        }
    }

    // MARK: - Start / stop

    private func performStart(_ configuration: Configuration) async throws -> MeetingID {
        guard state == .idle else { throw RecordingError.alreadyRecording }
        do {
            let available = try disk.availableBytes(for: paths.recordingsDirectory)
            if available < Self.diskStopBytes { throw RecordingError.insufficientDiskSpace(availableBytes: available) }
        } catch let error as RecordingError {
            throw error
        } catch {
            Self.log("disk space check at start", error)   // unknown free space does not block a recording
        }
        let startedAt = now().truncatedToMilliseconds   // stored at ms precision; keep memory equal to disk
        let id = MeetingID.make(start: startedAt, timeZone: timeZone)
        let clock = MeetingClock(origin: host.hostTime(), host: host)
        let device = configuration.device ?? sources.inputDevice(uid: configuration.microphoneUID)
        let initial = Manifest(
            id: id, title: nil, startedAt: startedAt, endedAt: nil, source: .live, device: device,
            language: configuration.language, tracks: [], pauses: [], bookmarks: [], status: .recording,
            silenceWarning: false, autonoteVersion: AutoNoteVersion.current)
        try await manifests.save(initial)

        meetingID = id; self.clock = clock; self.startedAt = startedAt
        saver = ManifestSaver(store: manifests, initial: initial)
        monitor = SilenceMonitor(start: .zero); silenceWarning = false; failedTracks = []
        micSilence = MicSilenceWatch(); micAwaited = false
        micMutes = []
        toldNotArriving = []; micDetachedAt = nil; writerFailedTracks = []
        lastDiskCheck = nil; diskLowReported = false; diskStopRequested = false
        stats = [.mic: TrackStatistics(), .system: TrackStatistics()]
        recentPeaks = [.mic: RecentPeakWindow(), .system: RecentPeakWindow()]
        writers = TrackWriters(meetingDirectory: paths.meetingDirectory(id))
        do {
            let (changes, failures) = writers.transition { try $0.open(at: .zero) }
            if let (_, error) = failures.first { throw error }
            try await persist { $0.apply(changes) }
        } catch {
            await abandonStart(id)
            throw error
        }

        let queue = ChunkQueue()
        self.queue = queue; processed = 0
        consumer = Task { await self.consume(queue.stream) }
        healthSources = [:]
        Self.logger.notice("\(id.rawValue, privacy: .public): recording starting; \(MachineReport.summary(), privacy: .public); \(MeetingAppWatch.runningLine(), privacy: .public)")
        routeMonitor = sources.makeRouteMonitor()
        routeMonitor?.start(label: id.rawValue)

        // Microphone first: a permission refusal must stop the start before system audio is touched.
        var micError: (any Error)?
        var systemError: (any Error)?
        let mic = sources.makeMicrophoneSource(deviceUID: configuration.microphoneUID, clock: clock)
        do {
            try await mic.start(onBuffer: queue.onBuffer(for: .mic))
            micSource = mic
            watchHealth(of: mic, track: .mic, meeting: id)
        } catch AudioSourceError.microphonePermission(let status) {
            await abandonStart(id)
            throw RecordingError.microphonePermission(status)
        } catch {
            micError = error
        }
        let system = sources.makeSystemSource(clock: clock)
        do {
            try await system.start(onBuffer: queue.onBuffer(for: .system))
            systemSource = system
            watchHealth(of: system, track: .system, meeting: id)
        } catch {
            systemError = error
        }
        if let micError, let systemError {
            await abandonStart(id)
            throw RecordingError.allSourcesFailed("\(String(describing: micError)); \(String(describing: systemError))")
        }

        state = .recording(id)
        let microphone = configuration.microphoneUID == nil ? "default input" : "device"
        let failed = [(Track.mic, micError), (.system, systemError)].compactMap { $0.1 == nil ? nil : $0.0.rawValue }
        Self.logger.notice("\(id.rawValue, privacy: .public): recording started (mic: \(microphone, privacy: .public), \(configuration.microphoneUID ?? "-", privacy: .public); failed tracks: \(failed.isEmpty ? "none" : failed.joined(separator: ","), privacy: .public))")
        broadcaster.yield(.started(id))
        for (track, error) in [(Track.mic, micError), (.system, systemError)] {
            if let error { await reportFailure(track, error) }
        }
        ticker = makeTicker(for: id)
        return id
    }

    /// Undoes a start that never reached `.recording`: no source is running at this point.
    private func abandonStart(_ id: MeetingID) async {
        Self.logger.notice("\(id.rawValue, privacy: .public): start abandoned before recording")
        await drainPipeline()
        _ = writers.transition { try $0.close(at: .zero) }   // the directory is deleted next; failures do not matter
        await saver?.flush()
        do { try await manifests.delete(id) } catch { Self.log("delete abandoned meeting", error) }
        clearMeeting()
    }

    private func performStop(reason: StopReason) async throws -> Manifest {
        let (id, clock) = try active()
        guard let saver else { throw RecordingError.notRecording }
        let end = clock.now()
        // Logged first, so a stop that hangs in a source is still on record.
        Self.logger.notice("\(id.rawValue, privacy: .public): recording stopping (reason: \(reason.rawValue, privacy: .public), recorded \(String(format: "%.1f", end.seconds), privacy: .public) s)")
        let running = [micSource, systemSource].compactMap { $0 }
        micSource = nil; systemSource = nil
        // Each source returns within its own stop timeout (one caught in the middle of a rebuild: within two).
        await withTaskGroup(of: Void.self) { group in
            for source in running { group.addTask { await source.stop() } }
        }
        ticker?.cancel()   // not awaited: a tick in flight re-checks the meeting after its awaits (see `tick()`)
        monitor = nil      // a tick landing during the final save must not queue `silenceWarning = true` after it
        await drainPipeline()

        let (changes, failures) = writers.transition { try $0.close(at: end) }
        await reportWriterFailures(failures)
        routeMonitor?.stop()
        // Paused time is nobody's loss: it is left out of the suspect seconds, of the microphone's missing seconds
        // and of the length the threshold is taken from.
        let pauses = saver.latest.pauses
        let pausedSeconds = pauses.reduce(0.0) { $0 + max(0, ($1.end ?? end).seconds - $1.start.seconds) }
        // Neither is the time after the microphone was detached for good (the grace time before an automatic stop).
        // Nor the time the microphone was muted: its audio was dropped on purpose.
        let health = trackHealth(until: end, pauses: pauses, micAwaySince: micDetachedAt,
                                 micMutes: micMutes, meeting: id)
        let loss = AudioLossRule.evaluate(health: health, failedTracks: failedTracks,
                                          recordedSeconds: max(0, end.seconds - pausedSeconds))
        if let loss {
            let detail = loss.map { "\($0.track.rawValue) \($0.seconds) s\($0.sourceFailed ? " (source failed)" : "")" }.joined(separator: ", ")
            Self.logger.notice("\(id.rawValue, privacy: .public): audio loss: \(detail, privacy: .public)")
        }
        let mutes = micMutes
        let endedAt = startedAt.addingTimeInterval(end.seconds).truncatedToMilliseconds   // returned == saved
        let status: MeetingStatus = end.seconds < Self.minimumDurationSeconds ? .tooShort : .recorded
        let finish: @Sendable (inout Manifest) -> Void = { m in
            if let i = m.pauses.lastIndex(where: { $0.end == nil }) { m.pauses[i].end = end }
            // The session's own list, so a mute whose save failed is still on record; an open one ends at the stop.
            if !mutes.isEmpty {
                m.micMutes = mutes.map { PauseInterval(start: $0.start, end: $0.end ?? end) }
            }
            m.apply(changes)
            m.endedAt = endedAt
            m.status = status
            if let health { m.audioHealth = health }
            if let loss { m.audioLoss = loss }
        }
        let result: Result<Manifest, any Error>
        do {
            result = .success(try await saver.enqueue(finish).value.get())
        } catch {
            // The on-disk manifest stays `.recording`; crash recovery repairs it at the next launch.
            Self.log("final manifest save", error)
            var manifest = saver.latest
            finish(&manifest)
            result = .failure(error)
            broadcaster.yield(.stopped(manifest, reason))
        }
        if case .success(let manifest) = result { broadcaster.yield(.stopped(manifest, reason)) }
        Self.logger.notice("\(id.rawValue, privacy: .public): recording stopped (reason: \(reason.rawValue, privacy: .public), \(String(format: "%.1f", end.seconds), privacy: .public) s, status: \(status.rawValue, privacy: .public), saved: \(result.isSuccess ? "yes" : "no", privacy: .public))")
        clearMeeting()
        return try result.get()
    }

    /// Ends a meeting that stopped or never started: also finishes every `audio(for:)` stream.
    private func clearMeeting() {
        for subscriber in audioSubscribers.values { subscriber.continuation.finish() }
        audioSubscribers = [:]
        state = .idle
        micMutes = []
        meetingID = nil; clock = nil; monitor = nil; writers = TrackWriters(); saver = nil
        micSource = nil; systemSource = nil; ticker = nil
        queue = nil; consumer = nil
        routeMonitor?.stop(); routeMonitor = nil
        for list in healthSources.values {
            for h in list { h.setFailureObserver(nil); h.setNotArrivingObserver(nil); h.setRecoveryObserver(nil) }
        }
        healthSources = [:]
        failedTracks = []
        toldNotArriving = []; micDetachedAt = nil; writerFailedTracks = []
    }

    // MARK: - Source health (diagnostics)

    /// Remembers `source`'s counters for the manifest, and turns its runtime give-up into the usual source failure.
    private func watchHealth(of source: any AudioSource, track: Track, meeting id: MeetingID) {
        guard let health = source.health else { return }
        healthSources[track, default: []].append(health)
        if isDropped(track) { health.setPaused(true) }   // a microphone attached during a pause or while muted
        health.setFailureObserver { [weak self] message in
            Task { await self?.sourceStoppedDelivering(track, message: message, meeting: id) }
        }
        health.setRecoveryObserver { [weak self] in
            Task { await self?.sourceDeliversAgain(track, meeting: id) }
        }
        health.setNotArrivingObserver { [weak self] seconds in
            Task { await self?.audioNotArriving(track, seconds: seconds, from: health, meeting: id) }
        }
    }

    /// A track whose audio is dropped right now: every track while paused, the microphone also while it is muted.
    private func isDropped(_ track: Track) -> Bool {
        if case .paused = state { return true }
        return track == .mic && microphoneMuted
    }

    /// Sources go on delivering through a pause or a mute; they only learn of it so they leave zeros alone and say
    /// nothing about audio not arriving meanwhile.
    private func updateSourcesPaused() {
        for (track, list) in healthSources {
            let dropped = isDropped(track)
            for h in list { h.setPaused(dropped) }
        }
    }

    /// The source keeps running and keeps trying; the listener (a notification) tells the user while it still helps.
    /// `seconds` nil: audio is heard again, so what was told is taken back.
    private func audioNotArriving(_ track: Track, seconds: Int?, from health: SourceHealth, meeting id: MeetingID) async {
        guard meetingID == id, state != .idle else { return }
        guard let seconds else {
            guard toldNotArriving.remove(track) != nil else { return }
            Self.logger.notice("\(id.rawValue, privacy: .public): \(track.rawValue, privacy: .public) audio is arriving again")
            broadcaster.yield(.audioArrivingAgain(track))
            return
        }
        guard !failedTracks.contains(track) else { return }
        guard case .recording = state, !isDropped(track) else {
            // Paused (or the microphone muted) meanwhile: not told, so the source may say it again afterwards.
            health.forgetNotArriving()
            return
        }
        Self.logger.notice("\(id.rawValue, privacy: .public): \(track.rawValue, privacy: .public) audio is not arriving (\(seconds, privacy: .public) s)")
        toldNotArriving.insert(track)
        let heardBefore = (healthSources[track] ?? []).contains { $0.nonZeroCallbacks > 0 }
        broadcaster.yield(.audioNotArriving(track, seconds: seconds, heardBefore: heardBefore))
        guard track == .system else { return }
        // One notice about system audio: the general silence warning would say the same in vaguer words. The
        // manifest's flag is set as that warning would have set it.
        monitor?.systemAudioWasToldAbout()
        guard !silenceWarning else { return }
        silenceWarning = true
        do { try await persist { $0.silenceWarning = true } } catch { Self.log("silence flag save", error) }
    }

    private func sourceDeliversAgain(_ track: Track, meeting id: MeetingID) {
        guard meetingID == id, state != .idle else { return }
        sourceRecovered(track)
    }

    /// Takes a source's failure back. A writer's failure stays: that track drops every later chunk.
    private func sourceRecovered(_ track: Track) {
        guard failedTracks.contains(track), !writerFailedTracks.contains(track) else { return }
        failedTracks.remove(track)
        Self.logger.notice("\(self.meetingID?.rawValue ?? "-", privacy: .public): \(track.rawValue, privacy: .public) is being recorded again after its failure")
        broadcaster.yield(.sourceRecovered(track))
    }

    private func sourceStoppedDelivering(_ track: Track, message: String, meeting id: MeetingID) async {
        guard meetingID == id, state != .idle else { return }
        await reportFailure(track, SourceRuntimeFailure(message: message))
    }

    /// Per track with counters: seconds without callbacks, seconds of all-zero samples, rebuilds, dropped frames,
    /// (system audio) the seconds of both kinds in which another process was playing and (microphone) the longest
    /// silence `micSilence` counted. Also logged.
    private func trackHealth(until end: TimelineTime, pauses: [PauseInterval], micAwaySince: TimelineTime?,
                             micMutes: [PauseInterval], meeting id: MeetingID) -> [TrackHealth]? {
        let result = [Track.mic, .system].compactMap { track -> TrackHealth? in
            guard let list = healthSources[track], !list.isEmpty else { return nil }
            let away = track == .mic ? (micAwaySince.map { [PauseInterval(start: $0)] } ?? []) + micMutes : []
            var health = SourceHealth.summary(track: track, sources: list, endSeconds: end.seconds, pauses: pauses + away)
            if track == .mic { health.longestSilenceSeconds = Int(micSilence.longestSeconds) }
            return health
        }
        for h in result {
            let suspect = h.suspectZeroSeconds.map { ", while another process played: all zero \($0) s, no callbacks \(h.suspectNoCallbackSeconds ?? 0) s" } ?? ""
            let longest = h.longestSilenceSeconds.map { ", longest silence \($0) s" } ?? ""
            Self.logger.notice("\(id.rawValue, privacy: .public): \(h.track.rawValue, privacy: .public) health: no callbacks \(h.noCallbackSeconds, privacy: .public) s, all zero \(h.zeroSeconds, privacy: .public) s\(longest, privacy: .public), rebuilds \(h.restarts, privacy: .public), callbacks \(h.callbacks, privacy: .public), dropped frames \(h.droppedFrames ?? 0, privacy: .public)\(suspect, privacy: .public)")
        }
        return result.isEmpty ? nil : result
    }

    private func makeTicker(for id: MeetingID) -> Task<Void, Never> {
        let interval = tickInterval
        return Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self else { return }
                await self.scheduledTick(id)
            }
        }
    }

    /// A ticker cancelled by `stop` may still wake once; it must not tick the next meeting.
    private func scheduledTick(_ id: MeetingID) async {
        guard meetingID == id else { return }
        await tick()
    }

    // MARK: - Helpers

    /// The current meeting, or `.notRecording` when idle.
    private func active() throws -> (MeetingID, MeetingClock) {
        guard state != .idle, let meetingID, let clock else { throw RecordingError.notRecording }
        return (meetingID, clock)
    }

    /// The first failure of a track's writer is reported; that track's later chunks are dropped.
    func reportWriterFailures(_ failures: [(Track, any Error)]) async {
        for (track, error) in failures where writers.markFailed(track) {
            writerFailedTracks.insert(track)
            await reportFailure(track, error)
        }
    }

    /// `.sourceFailed` (`.sourceNotPermitted` when the permission is what is missing) plus the manifest's
    /// `silenceWarning` flag.
    private func reportFailure(_ track: Track, _ error: any Error) async {
        Self.log("\(track.rawValue) source", error)
        failedTracks.insert(track)
        toldNotArriving.remove(track)
        monitor?.wasToldAbout(track)   // one notice per cause: no silence warning on top of the failure
        if case AudioSourceError.systemAudioPermission(let status) = error {
            broadcaster.yield(.sourceNotPermitted(track, asked: status == .notDetermined))
        } else {
            broadcaster.yield(.sourceFailed(track, message: String(describing: error)))
        }
        guard !silenceWarning else { return }
        silenceWarning = true
        do { try await persist { $0.silenceWarning = true } } catch { Self.log("silence flag save", error) }
    }

    @discardableResult
    func persist(_ body: @escaping @Sendable (inout Manifest) -> Void) async throws -> Manifest {
        guard let saver else { throw RecordingError.notRecording }
        return try await saver.enqueue(body).value.get()   // enqueued synchronously, so actor call order is kept
    }

    private func serialized<T>(_ body: () async throws -> T) async throws -> T {
        if !gate.tryEnter() { await withCheckedContinuation { gate.wait($0) } }
        defer { gate.leave() }
        return try await body()
    }

    static func log(_ what: String, _ error: any Error) {
        logger.error("\(what, privacy: .public) failed: \(String(describing: error), privacy: .public)")
    }
}

private extension Result {
    var isSuccess: Bool { if case .success = self { true } else { false } }
}
