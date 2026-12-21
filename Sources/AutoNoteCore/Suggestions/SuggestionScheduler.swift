import Foundation
import Synchronization

/// Something a person should know about a plugin that gives nothing.
public struct SuggestionWarning: Equatable, Sendable {
    /// The plugin's name, or 「Plugin のフォルダ」.
    public var name: String
    public var message: String

    public init(name: String, message: String) { self.name = name; self.message = message }
}

/// One meeting's suggestions as the recording screen shows them.
public struct SuggestionUpdate: Equatable, Sendable {
    public var meetingID: MeetingID
    /// Newest first.
    public var suggestions: [Suggestion]
    public var warnings: [SuggestionWarning]
    /// The names of the plugins that get what is said in the meeting.
    public var receivers: [String]
    /// False until the live transcript starts (for good when it could not be started); no plugin runs before that.
    public var transcriptStarted: Bool
    /// Whether a plugin has answered in this meeting (it decides 「（まだありません）」 versus 「（なし）」).
    public var hasReply: Bool

    public init(meetingID: MeetingID, suggestions: [Suggestion] = [], warnings: [SuggestionWarning] = [],
                receivers: [String] = [], transcriptStarted: Bool = false, hasReply: Bool = false) {
        self.meetingID = meetingID; self.suggestions = suggestions; self.warnings = warnings
        self.receivers = receivers; self.transcriptStarted = transcriptStarted; self.hasReply = hasReply
    }
}

/// Runs the suggestion plugins of each recorded meeting: every plugin on its own, one run at a time, while there are
/// new confirmed utterances or a changed live summary and its interval has passed. It only reads the confirmed
/// utterances and the summary, so nothing here can hold up the recording, the transcription or the summary. The
/// folder and the settings are read again on every tick: a plugin can be added, removed or switched off while recording.
public actor SuggestionScheduler: SuggestionPort {
    public struct Dependencies: Sendable {
        /// The plugins switched off; nil when that is not known (then none runs).
        public var switchedOff: @Sendable () async -> Set<String>?
        public var listing: @Sendable () async -> SuggestionPluginListing
        /// What the plugins are told about the meeting now; nil when it no longer exists.
        public var meeting: @Sendable (MeetingID) async -> SuggestionInput.Meeting?
        public var run: @Sendable (SuggestionPlugin, SuggestionInput) async -> SuggestionRun
        public var save: @Sendable (MeetingID, SuggestionList) async -> Void
        /// A failed run and the plugin's id, for the person who writes the plugin.
        public var keepFailedOutput: @Sendable (MeetingID, String, SuggestionRun) async -> Void
        /// Never given anything a plugin wrote.
        public var log: @Sendable (String) -> Void
        public var clock: any QueueClock

        public init(switchedOff: @Sendable @escaping () async -> Set<String>?,
                    listing: @Sendable @escaping () async -> SuggestionPluginListing,
                    meeting: @Sendable @escaping (MeetingID) async -> SuggestionInput.Meeting?,
                    run: @Sendable @escaping (SuggestionPlugin, SuggestionInput) async -> SuggestionRun,
                    save: @Sendable @escaping (MeetingID, SuggestionList) async -> Void,
                    keepFailedOutput: @Sendable @escaping (MeetingID, String, SuggestionRun) async -> Void,
                    log: @Sendable @escaping (String) -> Void,
                    clock: any QueueClock) {
            self.switchedOff = switchedOff; self.listing = listing; self.meeting = meeting; self.run = run
            self.save = save; self.keepFailedOutput = keepFailedOutput; self.log = log; self.clock = clock
        }
    }

    /// How often the folder, the settings and what is due are looked at while recording.
    public static let tickSeconds: TimeInterval = 2
    public static let folderName = "Plugin のフォルダ"

    /// What AutoNote remembers about a plugin during one meeting.
    private struct PluginState {
        var running = false
        /// Raised when the plugin is switched off or removed: a run started before that is not used.
        var generation = 0
        /// What it got in the last run that succeeded.
        var seen: Set<Utterance> = []
        var seenSummary: LiveSummaryOutput?
        var notBefore: Date?
        var hasReply = false
        var warning: String?
    }

    private struct Session {
        var stopped = false
        var transcriptStarted = false
        var confirmed: [Utterance] = []
        var summary: LiveSummaryOutput?
        var plugins: [String: PluginState] = [:]
        var list = SuggestionList()
        var saving = false
        /// As of the last tick.
        var active: [SuggestionPlugin] = []
        /// Why no plugin at all runs now.
        var blocked: SuggestionWarning?
        /// The current sleep, cancelled to end the session at once.
        var sleeper: Task<Void, Never>?
        var sleepingUntil: Date?
        var ended = false
    }

    private let deps: Dependencies
    private let work = CancellableTasks()
    private var sessions: [MeetingID: Session] = [:]
    private var paused = false
    private var subscribers: [UUID: AsyncStream<SuggestionUpdate>.Continuation] = [:]
    private(set) var latestUpdates: [MeetingID: SuggestionUpdate] = [:]

    public init(_ deps: Dependencies) { self.deps = deps }

    // MARK: - Inputs

    public func handle(_ e: RecordingEvent) {
        switch e {
        case .started(let id):
            paused = false
            for other in sessions.keys where other != id { stop(other) }
            begin(id)
        case .paused: paused = true
        case .resumed: paused = false
        case .stopped(let manifest, _):
            paused = false
            stop(manifest.id)
        default: break
        }
    }

    /// Follows each meeting's confirmed utterances until `feeds` ends. When the calling task is cancelled (quit),
    /// every plugin is killed before `Task.cancel()` returns.
    public func run(feeds: AsyncStream<LiveConfirmedFeed>) async {
        await withTaskCancellationHandler {
            for await feed in feeds { follow(feed) }
        } onCancel: { [work] in
            work.cancelAll()
        }
    }

    public func follow(summaries: AsyncStream<LiveSummaryUpdate>) async {
        for await update in summaries { sessions[update.meetingID]?.summary = update.state?.output }
    }

    /// Each subscriber gets the newest update of every meeting first, then every new one.
    public func updates() -> AsyncStream<SuggestionUpdate> {
        let (stream, continuation) = AsyncStream<SuggestionUpdate>.makeStream(bufferingPolicy: .bufferingNewest(32))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        subscribers[id] = continuation
        for update in latestUpdates.values { continuation.yield(update) }
        return stream
    }

    // MARK: - Test hooks

    /// True while the session sleeps toward a time that has not come (or is over), so nothing more happens by itself.
    func isSettled(_ id: MeetingID) -> Bool {
        guard let s = sessions[id] else { return false }
        return s.ended || s.sleepingUntil.map { $0 > deps.clock.now() } == true
    }

    func running(_ id: MeetingID) -> Set<String> { Set(sessions[id]?.plugins.filter(\.value.running).keys.map { $0 } ?? []) }
    func confirmed(_ id: MeetingID) -> [Utterance]? { sessions[id]?.confirmed }
    func summary(_ id: MeetingID) -> LiveSummaryOutput? { sessions[id]?.summary }

    // MARK: - Session

    private func begin(_ id: MeetingID) {
        guard sessions[id] == nil else { return }
        sessions[id] = Session()
        work.add { await self.drive(id) }
    }

    private func stop(_ id: MeetingID) {
        sessions[id]?.stopped = true
        sessions[id]?.sleeper?.cancel()
    }

    /// The feed can come before or after `.started`: they reach this actor on separate ways.
    private func follow(_ feed: LiveConfirmedFeed) {
        let id = feed.meetingID
        begin(id)
        sessions[id]?.transcriptStarted = true
        emit(id)
        work.add {
            for await list in feed.utterances { await self.confirm(list, in: id) }
        }
    }

    /// The words that settle after the stop are for no run: kept, they would stay until the app quits.
    func confirm(_ list: [Utterance], in id: MeetingID) {
        if sessions[id]?.stopped == false { sessions[id]?.confirmed = list }
    }

    private func drive(_ id: MeetingID) async {
        while sessions[id]?.stopped == false, !work.isCancelled {
            await tick(id)
            guard sessions[id]?.stopped == false else { break }
            let (clock, until) = (deps.clock, deps.clock.now().addingTimeInterval(Self.tickSeconds))
            let sleeper = Task { _ = try? await clock.sleep(until: until) }
            sessions[id]?.sleeper = sleeper
            sessions[id]?.sleepingUntil = until
            await withTaskCancellationHandler { await sleeper.value } onCancel: { sleeper.cancel() }
            sessions[id]?.sleepingUntil = nil
        }
        sessions[id]?.sleeper = nil
        sessions[id]?.ended = true
        tidy(id)
    }

    /// Lets go of what only a next run would need, once there will be none.
    private func tidy(_ id: MeetingID) {
        guard let s = sessions[id], s.ended, !s.plugins.values.contains(where: \.running) else { return }
        sessions[id]?.confirmed = []
        for key in s.plugins.keys { sessions[id]?.plugins[key]?.seen = [] }
    }

    private func tick(_ id: MeetingID) async {
        let listing = await deps.listing()
        // Without a plugin the settings are not even read.
        let known = listing.plugins.isEmpty ? [] : await deps.switchedOff()
        let off = known ?? []
        guard sessions[id]?.stopped == false else { return }
        let on = listing.plugins.filter { !off.contains($0.id) }
        drop(id, except: on)
        for plugin in on { note(plugin.problem, of: plugin, in: id) }
        let blocked = listing.problem.map { SuggestionWarning(name: Self.folderName, message: $0) }
            ?? (known == nil ? SuggestionWarning(name: SuggestionSwitches.name, message: SuggestionSwitches.unreadable) : nil)
        if let blocked, blocked != sessions[id]?.blocked { log(id, blocked.name, "nothing runs: \(blocked.message)") }
        sessions[id]?.blocked = blocked
        sessions[id]?.active = on
        let due = blocked != nil ? [] : listing.runnable.filter { !off.contains($0.id) && isDue($0, in: id) }
        if !due.isEmpty, let meeting = await deps.meeting(id) {
            // Paused or stopped while the meeting was read: `isDue` is asked again.
            for plugin in due where isDue(plugin, in: id) { start(plugin, meeting, in: id) }
        }
        emit(id)
    }

    /// A plugin that is switched off or gone loses its warning, and what it is still working on is not used.
    private func drop(_ id: MeetingID, except on: [SuggestionPlugin]) {
        let kept = Set(on.map(\.id))
        for old in sessions[id]?.active ?? [] where !kept.contains(old.id) {
            sessions[id]?.plugins[old.id]?.generation += 1
            sessions[id]?.plugins[old.id]?.warning = nil
            sessions[id]?.plugins[old.id]?.notBefore = nil
        }
    }

    /// Logs why a plugin cannot run, once for as long as the reason stays.
    private func note(_ problem: String?, of plugin: SuggestionPlugin, in id: MeetingID) {
        let before = sessions[id]?.active.first { $0.id == plugin.id }?.problem
        if let problem, problem != before { log(id, plugin.id, "cannot run: \(problem)") }
    }

    private func isDue(_ plugin: SuggestionPlugin, in id: MeetingID) -> Bool {
        guard !paused, !work.isCancelled, let s = sessions[id], !s.stopped, s.transcriptStarted else { return false }
        let p = s.plugins[plugin.id] ?? PluginState()
        guard !p.running, p.notBefore.map({ $0 <= deps.clock.now() }) ?? true else { return false }
        return s.summary != p.seenSummary || s.confirmed.contains { !p.seen.contains($0) }
    }

    private func start(_ plugin: SuggestionPlugin, _ meeting: SuggestionInput.Meeting, in id: MeetingID) {
        guard let s = sessions[id] else { return }
        var p = s.plugins[plugin.id] ?? PluginState()
        p.running = true
        p.notBefore = deps.clock.now().addingTimeInterval(plugin.interval)
        sessions[id]?.plugins[plugin.id] = p
        let input = SuggestionInput(meeting: meeting, utterances: s.confirmed, seen: p.seen, summary: s.summary,
                                    previous: s.list.items.filter { $0.plugin == plugin.id }.map(\.content))
        let generation = p.generation
        work.add {
            let run = await self.deps.run(plugin, input)
            await self.finish(plugin, generation, input, run, in: id)
        }
    }

    private func finish(_ plugin: SuggestionPlugin, _ generation: Int, _ input: SuggestionInput, _ run: SuggestionRun,
                        in id: MeetingID) async {
        // Asked again: after a stop no tick notices a switch, and a tick may be up to 2 seconds away.
        let off = await deps.switchedOff()?.contains(plugin.id) ?? false
        let gone = !(await deps.listing().plugins.contains { $0.id == plugin.id })
        sessions[id]?.plugins[plugin.id]?.running = false
        defer { tidy(id) }
        guard !off, !gone, sessions[id]?.plugins[plugin.id]?.generation == generation else { return }
        switch run.result {
        case .success(let reply):
            sessions[id]?.plugins[plugin.id]?.seen = Set(input.utterances)
            sessions[id]?.plugins[plugin.id]?.seenSummary = input.summary
            sessions[id]?.plugins[plugin.id]?.hasReply = true
            sessions[id]?.plugins[plugin.id]?.warning = reply.skipped.first.map {
                "返事のうち \(reply.skipped.count) 件を読めないため飛ばしました（\($0)）"
            }
            if let first = reply.skipped.first { log(id, plugin.id, "left out \(reply.skipped.count) unreadable (\(first))") }
            let now = deps.clock.now()
            let new = reply.suggestions.map {
                Suggestion(plugin: plugin.id, pluginName: plugin.name, content: $0, receivedAt: now)
            }
            let changed = sessions[id]?.list.add(new) ?? false
            emit(id)
            if changed { await save(id) }
        case .failure(.cancelled): break   // the app is quitting
        case .failure(let failure):
            // From the end: a plugin that always runs into a long time limit would otherwise never rest.
            sessions[id]?.plugins[plugin.id]?.notBefore = deps.clock.now().addingTimeInterval(plugin.interval)
            sessions[id]?.plugins[plugin.id]?.warning = run.failureMessage
            log(id, plugin.id, failure.kind)
            emit(id)
            await deps.keepFailedOutput(id, plugin.id, run)
        }
    }

    /// One save at a time per meeting, so that the newest list is the last one written.
    private func save(_ id: MeetingID) async {
        guard sessions[id]?.saving == false else { return }   // the save under way goes on with the newest list
        sessions[id]?.saving = true
        var written: SuggestionList?
        while let list = sessions[id]?.list, list != written {
            await deps.save(id, list)
            written = list
        }
        sessions[id]?.saving = false
    }

    private func log(_ id: MeetingID, _ who: String, _ what: String) { deps.log("\(id.rawValue) \(who): \(what)") }

    // MARK: - Updates

    /// Only when something on the screen changes.
    private func emit(_ id: MeetingID) {
        guard let s = sessions[id] else { return }
        var warnings = s.blocked.map { [$0] } ?? []
        if s.blocked == nil {
            warnings += s.active.compactMap { plugin in
                (plugin.problem ?? s.plugins[plugin.id]?.warning).map { SuggestionWarning(name: plugin.name, message: $0) }
            }
        }
        let update = SuggestionUpdate(
            meetingID: id, suggestions: s.list.items, warnings: warnings,
            receivers: s.blocked == nil ? s.active.filter { $0.problem == nil }.map(\.name) : [],
            transcriptStarted: s.transcriptStarted, hasReply: s.plugins.values.contains(where: \.hasReply))
        guard update != latestUpdates[id] else { return }
        latestUpdates[id] = update
        for continuation in subscribers.values { continuation.yield(update) }
    }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }
}

/// Tasks that are all cancelled together, from any thread and before `cancelAll()` returns; none starts after that.
private final class CancellableTasks: Sendable {
    private struct State { var cancelled = false; var tasks: [UUID: Task<Void, Never>] = [:] }

    private let state = Mutex(State())

    var isCancelled: Bool { state.withLock(\.cancelled) }

    func add(_ operation: @escaping @Sendable () async -> Void) {
        let id = UUID()
        state.withLock { s in
            guard !s.cancelled else { return }
            s.tasks[id] = Task.detached { [weak self] in
                await operation()
                self?.remove(id)
            }
        }
    }

    func cancelAll() {
        // Outside the lock: a task's cancellation handler runs here, and a finished task removes itself under it.
        let tasks = state.withLock { s in
            s.cancelled = true
            return Array(s.tasks.values)
        }
        tasks.forEach { $0.cancel() }
    }

    private func remove(_ id: UUID) { state.withLock { $0.tasks[id] = nil } }
}
