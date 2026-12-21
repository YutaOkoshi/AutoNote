import Foundation
import Synchronization
import Testing
@testable import AutoNoteCore
import AutoNoteTestSupport

/// Everything the scheduler reaches outside itself, scripted. A run takes no time unless its plugin is held.
private final class PluginWorld: Sendable {
    struct State {
        var switchedOff: Set<String>? = []
        var switchReads = 0
        var listing = SuggestionPluginListing()
        var meetingExists = true
        var replies: [String: SuggestionRun] = [:]
        var held: Set<String> = []
        var waiting: [String: CheckedContinuation<Void, Never>] = [:]
        var inputs: [(plugin: String, input: SuggestionInput)] = []
        var saved: [SuggestionList] = []
        var holdsSave = false
        var waitingSave: CheckedContinuation<Void, Never>?
        var keptFailures: [String] = []
        var logs: [String] = []
        var updates: [SuggestionUpdate] = []
        var cancelled: [String] = []
    }

    let state = Mutex(State())

    subscript<T: Sendable>(_ path: KeyPath<State, T> & Sendable) -> T { state.withLock { $0[keyPath: path] } }
    func change(_ body: (inout sending State) -> Void) { state.withLock { body(&$0) } }

    func run(_ plugin: SuggestionPlugin, _ input: SuggestionInput) async -> SuggestionRun {
        change { $0.inputs.append((plugin.id, input)) }
        if state.withLock({ $0.held.contains(plugin.id) }) {
            await withTaskCancellationHandler {
                await withCheckedContinuation { c in change { $0.waiting[plugin.id] = c } }
            } onCancel: {
                change { $0.cancelled.append(plugin.id) }
                release(plugin.id)
            }
        }
        return state.withLock { $0.replies[plugin.id] } ?? SuggestionRun(result: .success(SuggestionReply()))
    }

    /// Slow when `holdsSave`: the list counts as written only once the save is released.
    func save(_ list: SuggestionList) async {
        if state.withLock({ $0.holdsSave }) {
            await withCheckedContinuation { c in change { $0.waitingSave = c } }
        }
        change { $0.saved.append(list) }
    }

    func releaseSave() {
        state.withLock { s in
            s.holdsSave = false
            defer { s.waitingSave = nil }
            return s.waitingSave
        }?.resume()
    }

    func release(_ plugin: String) {
        state.withLock { s in
            s.held.remove(plugin)
            return s.waiting.removeValue(forKey: plugin)
        }?.resume()
    }
}

private struct Harness {
    let world = PluginWorld()
    let clock = FakeQueueClock()
    let scheduler: SuggestionScheduler
    let id = MeetingID(rawValue: "20261221-1000-aaaa")
    let feeds: AsyncStream<LiveConfirmedFeed>.Continuation
    let summaries: AsyncStream<LiveSummaryUpdate>.Continuation
    let utterances: AsyncStream<[Utterance]>.Continuation
    private let utteranceStream: AsyncStream<[Utterance]>
    let runTask: Task<Void, Never>
    private let others: [Task<Void, Never>]

    init(_ plugins: [SuggestionPlugin]) async {
        let world = world
        world.change { $0.listing = SuggestionPluginListing(plugins: plugins) }
        scheduler = SuggestionScheduler(.init(
            switchedOff: { world.state.withLock { $0.switchReads += 1; return $0.switchedOff } },
            listing: { world[\.listing] },
            meeting: { id in world[\.meetingExists] ? .init(id: id, startedAt: Samples.start, language: .ja) : nil },
            run: { await world.run($0, $1) },
            save: { _, list in await world.save(list) },
            keepFailedOutput: { _, plugin, _ in world.change { $0.keptFailures.append(plugin) } },
            log: { line in world.change { $0.logs.append(line) } },
            clock: clock))
        let (feedStream, feeds) = AsyncStream<LiveConfirmedFeed>.makeStream()
        let (summaryStream, summaries) = AsyncStream<LiveSummaryUpdate>.makeStream()
        self.feeds = feeds
        self.summaries = summaries
        (utteranceStream, utterances) = AsyncStream<[Utterance]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let scheduler = scheduler
        let updates = await scheduler.updates()
        runTask = Task { await scheduler.run(feeds: feedStream) }
        others = [Task { await scheduler.follow(summaries: summaryStream) },
                  Task { for await u in updates { world.change { $0.updates.append(u) } } }]
    }

    func end() {
        runTask.cancel()
        others.forEach { $0.cancel() }
    }

    /// The recording has started, and (unless `transcript` is false) the live transcript too.
    func start(transcript: Bool = true) async throws {
        await scheduler.handle(.started(id))
        if transcript {
            feeds.yield(LiveConfirmedFeed(meetingID: id, utterances: utteranceStream))
            try await waitUntil { await scheduler.latestUpdates[id]?.transcriptStarted == true }
        }
        try await settle()
    }

    func say(_ list: [Utterance]) async throws {
        utterances.yield(list)
        try await waitUntil { await scheduler.confirmed(id) == list }
    }

    func summarize(_ topic: String) async throws {
        let state = LiveSummaryState(now: topic, decisions: [], todos: [], consumedThrough: 0, updatedAt: Samples.start)
        summaries.yield(LiveSummaryUpdate(meetingID: id, state: state, status: .active))
        try await waitUntil { await scheduler.summary(id)?.now == topic }
    }

    /// Lets time pass one tick at a time; every run that is not held ends at once.
    func pass(_ seconds: Double) async throws {
        var left = seconds
        while left > 0 {
            clock.advance(by: min(left, SuggestionScheduler.tickSeconds))
            left -= SuggestionScheduler.tickSeconds
            try await settle()
        }
    }

    func settle() async throws {
        try await waitUntil {
            let running = await scheduler.running(id)
            let waiting = world.state.withLock { Set($0.waiting.keys) }
            return await scheduler.isSettled(id) && running == waiting
        }
    }

    func stop() async throws {
        await scheduler.handle(.stopped(manifest, .manual))
        try await settle()
    }

    var manifest: Manifest {
        var m = Samples.manifest
        m.id = id
        return m
    }

    func reply(_ plugin: String, _ titles: String..., id: String? = nil) {
        let reply = SuggestionReply(suggestions: titles.map { SuggestionContent(id: id, title: $0) })
        world.change { $0.replies[plugin] = SuggestionRun(result: .success(reply)) }
    }

    func fail(_ plugin: String, _ failure: SuggestionFailure = .exited(1), said: String = "だめ") {
        world.change { $0.replies[plugin] = SuggestionRun(result: .failure(failure), stderr: Data(said.utf8)) }
    }

    func runs(_ plugin: String = "a") -> [SuggestionInput] {
        world.state.withLock { $0.inputs.filter { $0.plugin == plugin }.map(\.input) }
    }

    func latest() async throws -> SuggestionUpdate { try #require(await scheduler.latestUpdates[id]) }
}

private func plugin(_ id: String = "a", interval: Double = 20, problem: String? = nil) -> SuggestionPlugin {
    SuggestionPlugin(id: id, name: id.uppercased(), executable: URL(filePath: "/x/\(id)"), interval: interval, problem: problem)
}

@Suite struct SuggestionSchedulerTests {
    private let one = u(1, .other, "SLA"), two = u(2, .me, "はい"), three = u(3, .other, "次")

    @Test func withoutPluginsNothingRunsAndNothingShows() async throws {
        let h = await Harness([])
        defer { h.end() }
        try await h.start()
        try await h.say([one])
        try await h.pass(60)
        #expect(h.runs().isEmpty)
        #expect(SuggestionPresentation.section(try await h.latest()) == nil)
        #expect(h.world[\.logs].isEmpty && h.world[\.saved].isEmpty && h.world[\.switchReads] == 0)
    }

    @Test func aPluginRunsOnNewWordsAndItsSuggestionsShow() async throws {
        let h = await Harness([plugin()])
        defer { h.end() }
        h.reply("a", "SLA とは")
        try await h.start()
        try await h.pass(4)
        #expect(h.runs().isEmpty)   // nobody has said anything
        #expect(try await h.latest().receivers == ["A"])
        try await h.say([one])
        try await h.pass(2)
        #expect(h.runs().map(\.utterances) == [[one]])
        let update = try await h.latest()
        #expect(update.suggestions.map(\.title) == ["SLA とは"])
        #expect(update.suggestions.first?.pluginName == "A" && update.hasReply)
        #expect(h.world[\.saved].map { $0.items.map(\.title) } == [["SLA とは"]])
        try await waitUntil { h.world[\.updates].last == update }
        try await h.pass(60)
        #expect(h.runs().count == 1)   // nothing new since
    }

    @Test func theIntervalCountsFromTheStartOfTheLastRun() async throws {
        let h = await Harness([plugin(interval: 10)])
        defer { h.end() }
        try await h.start()
        try await h.say([one])
        try await h.pass(2)
        try await h.say([one, two])
        try await h.pass(8)
        #expect(h.runs().count == 1)
        try await h.pass(2)
        #expect(h.runs().count == 2)
        #expect(h.runs().last?.seen == [one])
        #expect(h.runs().last?.utterances == [one, two])
    }

    /// The run started before it was said, so it has not been handed over, although the run ended after.
    @Test func whatIsSaidDuringARunIsNewInTheNext() async throws {
        let h = await Harness([plugin(interval: 0)])
        defer { h.end() }
        h.world.change { $0.held = ["a"] }
        try await h.start()
        try await h.say([one])
        try await h.pass(2)
        try await h.say([one, two])
        try await h.pass(20)
        #expect(h.runs().count == 1)   // never two at once
        h.world.release("a")
        try await h.settle()
        try await h.pass(2)
        #expect(h.runs().count == 2)
        #expect(h.runs().last?.seen == [one])
    }

    @Test func aChangedSummaryIsAReasonToRun() async throws {
        let h = await Harness([plugin(interval: 0)])
        defer { h.end() }
        try await h.start()
        try await h.say([one])
        try await h.pass(2)
        #expect(h.runs().last?.summary == nil)
        try await h.summarize("保守契約")
        try await h.pass(6)
        #expect(h.runs().count == 2)
        #expect(h.runs().last?.summary?.now == "保守契約")
        #expect(h.runs().last?.seen == [one])
    }

    @Test func aSlowPluginDoesNotHoldUpAnother() async throws {
        let h = await Harness([plugin("a", interval: 0), plugin("b", interval: 0)])
        defer { h.end() }
        h.world.change { $0.held = ["a"] }
        h.reply("b", "b1")
        try await h.start()
        try await h.say([one])
        try await h.pass(2)
        try await h.say([one, two])
        try await h.pass(2)
        #expect(h.runs("a").count == 1 && h.runs("b").count == 2)
        #expect(try await h.latest().suggestions.map(\.title) == ["b1"])
        h.world.release("a")
    }

    /// Two saves at once could end in the wrong order and leave the older list in the file.
    @Test func theNewestListIsTheLastOneSaved() async throws {
        let h = await Harness([plugin("a"), plugin("b")])
        defer { h.end() }
        h.reply("a", "A")
        h.reply("b", "B")
        h.world.change { $0.holdsSave = true; $0.held = ["b"] }
        try await h.start()
        try await h.say([one])
        try await h.pass(2)
        try await waitUntil { h.world.state.withLock { $0.waitingSave != nil } }
        h.world.release("b")
        try await waitUntil { await h.scheduler.latestUpdates[h.id]?.suggestions.count == 2 }
        try await h.settle()
        #expect(h.world[\.saved].isEmpty)   // B waits for the save of A
        h.world.releaseSave()
        try await waitUntil { h.world[\.saved].count == 2 }
        #expect(h.world[\.saved].map { $0.items.map(\.content.title) } == [["A"], ["B", "A"]])
    }

    @Test func aPluginGetsItsOwnSuggestionsBack() async throws {
        let h = await Harness([plugin("a", interval: 0), plugin("b", interval: 0)])
        defer { h.end() }
        h.reply("a", "a1")
        h.reply("b", "b1")
        try await h.start()
        try await h.say([one])
        try await h.pass(2)
        try await h.say([one, two])
        try await h.pass(2)
        #expect(h.runs("a").last?.previous == [SuggestionContent(title: "a1")])
        #expect(h.runs("b").last?.previous == [SuggestionContent(title: "b1")])
    }

    // MARK: - Failures

    /// The words stay new and it is tried again without new ones, `interval` after the failure ended.
    @Test func aFailureShowsIsLoggedAndIsTriedAgain() async throws {
        let h = await Harness([plugin(interval: 10)])
        defer { h.end() }
        h.fail("a", .exited(3), said: "秘密の話")
        h.world.change { $0.held = ["a"] }
        try await h.start()
        try await h.say([one])
        try await h.pass(2)
        try await h.pass(30)          // the failing run takes long
        h.world.release("a")
        try await h.settle()
        #expect(try await h.latest().warnings == [SuggestionWarning(name: "A", message: "失敗しました（終了コード 3）: 秘密の話")])
        #expect(h.world[\.logs] == ["\(h.id.rawValue) a: exit 3"])
        try await waitUntil { h.world[\.keptFailures] == ["a"] }
        try await h.pass(8)
        #expect(h.runs().count == 1)
        h.reply("a", "できた")
        try await h.pass(2)
        #expect(h.runs().count == 2)
        #expect(h.runs().last?.seen.isEmpty == true)
        #expect(try await h.latest().warnings.isEmpty)
        #expect(try await h.latest().suggestions.map(\.title) == ["できた"])
    }

    @Test func partsThatCannotBeReadAreReportedAndTheRestShows() async throws {
        let h = await Harness([plugin()])
        defer { h.end() }
        h.world.change {
            $0.replies["a"] = SuggestionRun(result: .success(SuggestionReply(
                suggestions: [SuggestionContent(title: "良い")], skipped: ["suggestions[1]: title がありません", "suggestions[2]: x"])))
        }
        try await h.start()
        try await h.say([one])
        try await h.pass(30)
        #expect(h.runs().count == 1)   // it counts as a success
        let update = try await h.latest()
        #expect(update.suggestions.count == 1)
        #expect(update.warnings.map(\.message) == ["返事のうち 2 件を読めないため飛ばしました（suggestions[1]: title がありません）"])
        #expect(h.world[\.logs] == ["\(h.id.rawValue) a: left out 2 unreadable (suggestions[1]: title がありません)"])
    }

    @Test func aPluginThatCannotRunIsShownAndLoggedOnce() async throws {
        let h = await Harness([plugin(problem: "実行できる権限がありません")])
        defer { h.end() }
        try await h.start()
        try await h.say([one])
        try await h.pass(20)
        #expect(h.runs().isEmpty)
        let update = try await h.latest()
        #expect(update.warnings == [SuggestionWarning(name: "A", message: "実行できる権限がありません")])
        #expect(update.receivers.isEmpty)
        #expect(h.world[\.logs] == ["\(h.id.rawValue) a: cannot run: 実行できる権限がありません"])
    }

    @Test func aFolderThatCannotBeUsedRunsNothingAndSaysSoOnce() async throws {
        let h = await Harness([plugin()])
        defer { h.end() }
        h.world.change { $0.listing.problem = "だめ" }
        try await h.start()
        try await h.say([one])
        try await h.pass(20)
        #expect(h.runs().isEmpty)
        #expect(try await h.latest().warnings == [SuggestionWarning(name: "Plugin のフォルダ", message: "だめ")])
        #expect(try await h.latest().receivers.isEmpty)
        #expect(h.world[\.logs].count == 1)
    }

    /// It may be off because it sends the meeting somewhere.
    @Test func whileTheSwitchesAreNotKnownNothingRuns() async throws {
        let h = await Harness([plugin()])
        defer { h.end() }
        h.world.change { $0.switchedOff = nil }
        try await h.start()
        try await h.say([one])
        try await h.pass(20)
        #expect(h.runs().isEmpty)
        #expect(try await h.latest().warnings == [SuggestionWarning(name: "Plugin のスイッチ", message: SuggestionSwitches.unreadable)])
        #expect(try await h.latest().receivers.isEmpty)
        #expect(h.world[\.logs].count == 1)
        h.world.change { $0.switchedOff = [] }
        try await h.pass(2)
        #expect(h.runs().count == 1)
        #expect(try await h.latest().warnings.isEmpty)
    }

    // MARK: - Added, removed, switched off

    @Test func aPluginAddedWhileRecordingGetsEverythingSaidSoFar() async throws {
        let h = await Harness([])
        defer { h.end() }
        try await h.start()
        try await h.say([one, two])
        try await h.pass(10)
        h.world.change { $0.listing.plugins = [plugin()] }
        try await h.pass(2)
        #expect(h.runs().map(\.utterances) == [[one, two]])
        #expect(h.runs().first?.seen.isEmpty == true)
    }

    @Test(arguments: [true, false])
    func switchingOffOrRemovingDropsTheWarningAndKeepsTheSuggestions(_ removes: Bool) async throws {
        let h = await Harness([plugin(interval: 0)])
        defer { h.end() }
        h.reply("a", "a1")
        try await h.start()
        try await h.say([one])
        try await h.pass(2)
        h.fail("a")
        try await h.say([one, two])
        try await h.pass(2)
        #expect(try await h.latest().warnings.count == 1)
        let before = h.runs().count
        h.world.change { if removes { $0.listing.plugins = [] } else { $0.switchedOff = ["a"] } }
        try await h.pass(10)
        #expect(h.runs().count == before)
        let update = try await h.latest()
        #expect(update.warnings.isEmpty && update.receivers.isEmpty)
        #expect(update.suggestions.map(\.title) == ["a1"])
    }

    @Test(arguments: [true, false])
    func aRunThatEndsAfterTheSwitchOffIsNotUsed(_ backOn: Bool) async throws {
        let h = await Harness([plugin(interval: 1000)])
        defer { h.end() }
        h.reply("a", "遅い")
        h.world.change { $0.held = ["a"] }
        try await h.start()
        try await h.say([one])
        try await h.pass(2)
        h.world.change { $0.switchedOff = ["a"] }
        if backOn {
            try await h.pass(2)
            h.world.change { $0.switchedOff = [] }
            try await h.pass(2)
            #expect(h.runs().count == 1)   // still not two at once
        }
        h.world.release("a")
        try await h.settle()
        #expect(try await h.latest().suggestions.isEmpty)
        #expect(h.world[\.saved].isEmpty)
    }

    // MARK: - Recording states

    @Test func nothingStartsWhilePausedRetriesIncluded() async throws {
        let h = await Harness([plugin(interval: 0)])
        defer { h.end() }
        h.fail("a")
        try await h.start()
        try await h.say([one])
        try await h.pass(2)
        let before = h.runs().count
        await h.scheduler.handle(.paused(TimelineTime(seconds: 5)))
        try await h.pass(20)
        #expect(h.runs().count == before)
        await h.scheduler.handle(.resumed(TimelineTime(seconds: 5)))
        try await h.pass(2)
        #expect(h.runs().count == before + 1)
    }

    @Test func afterTheStopTheRunInFlightCountsAndNoneStarts() async throws {
        let h = await Harness([plugin(interval: 0)])
        defer { h.end() }
        h.reply("a", "最後")
        h.world.change { $0.held = ["a"] }
        try await h.start()
        try await h.say([one])
        try await h.pass(2)
        try await h.say([one, two])
        try await h.stop()
        h.world.release("a")
        try await h.settle()
        try await waitUntil { h.world[\.saved].count == 1 }
        #expect(try await h.latest().suggestions.map(\.title) == ["最後"])
        h.clock.advance(by: 60)
        try await h.settle()
        #expect(h.runs().count == 1)
        #expect(await h.scheduler.confirmed(h.id) == [])   // the words are let go
        await h.scheduler.confirm([one, two, three], in: h.id)   // the transcript settles its last words after the stop
        #expect(await h.scheduler.confirmed(h.id) == [])
    }

    @Test func withoutALiveTranscriptItSaysItWaits() async throws {
        let h = await Harness([plugin()])
        defer { h.end() }
        try await h.start(transcript: false)
        try await h.pass(10)
        #expect(h.runs().isEmpty)
        let update = try await h.latest()
        #expect(!update.transcriptStarted)
        #expect(SuggestionPresentation.section(update)?.placeholder == "リアルタイムの文字起こしが始まるのを待っています")
    }

    @Test func aMeetingThatIsGoneIsNotHandedOver() async throws {
        let h = await Harness([plugin()])
        defer { h.end() }
        h.world.change { $0.meetingExists = false }
        try await h.start()
        try await h.say([one])
        try await h.pass(10)
        #expect(h.runs().isEmpty)
    }

    /// The previous meeting's slow run neither blocks the plugin in the next meeting nor leaks into it.
    @Test func meetingsDoNotShareAnything() async throws {
        let h = await Harness([plugin(interval: 0)])
        defer { h.end() }
        h.reply("a", "前の会議")
        h.world.change { $0.held = ["a"] }
        try await h.start()
        try await h.say([one])
        try await h.pass(2)
        try await h.stop()
        let next = MeetingID(rawValue: "20261221-1100-bbbb")
        await h.scheduler.handle(.started(next))
        let (stream, utterances) = AsyncStream<[Utterance]>.makeStream()
        h.feeds.yield(LiveConfirmedFeed(meetingID: next, utterances: stream))
        utterances.yield([three])
        try await waitUntil { await h.scheduler.confirmed(next) == [three] }
        h.world.change { $0.held = [] }
        h.clock.advance(by: 2)
        try await waitUntil { h.runs().count == 2 }
        #expect(h.runs().last?.utterances == [three])
        #expect(h.runs().last?.previous.isEmpty == true)
        h.world.release("a")
        try await waitUntil { await h.scheduler.latestUpdates[h.id]?.suggestions.count == 1 }
    }

    /// Quitting: the plugins are told before `cancel()` returns, since the process is gone right after.
    @Test func cancellingReachesTheRunningPluginAtOnce() async throws {
        let h = await Harness([plugin()])
        defer { h.end() }
        h.world.change { $0.held = ["a"] }
        h.fail("a", .cancelled)
        try await h.start()
        try await h.say([one])
        try await h.pass(2)
        h.runTask.cancel()
        #expect(h.world[\.cancelled] == ["a"])
        try await waitUntil { await h.scheduler.running(h.id).isEmpty }
        #expect(h.world[\.logs].isEmpty && h.world[\.keptFailures].isEmpty)
    }

    @Test func aNewSubscriberGetsTheNewestUpdate() async throws {
        let h = await Harness([plugin()])
        defer { h.end() }
        try await h.start()
        let latest = try await h.latest()
        for await update in await h.scheduler.updates() {
            #expect(update == latest)
            break
        }
    }
}
